import Foundation
import Darwin

final class MacControlServer: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NSXPCConnection] = [:]

    override init() {
        listener = NSXPCListener(machServiceName: MacControlTransport.serviceName)
        super.init()
        listener.setConnectionCodeSigningRequirement(MacControlTransport.requirement(identifier: "com.luckyfish.LuckyClashMac"))
        listener.delegate = self
    }
    func start() { listener.resume() }
    func invalidateClients() {
        let clients = lock.withLock { let values = Array(connections.values); connections.removeAll(); return values }
        clients.forEach { $0.invalidate() }
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let owner = MacTunnelSession.owner,
              MacSessionPolicy.mayControl(owner: owner, console: MacControlTransport.consoleUID,
                                          peer: connection.effectiveUserIdentifier) else { return false }
        let key = ObjectIdentifier(connection)
        let accepted = lock.withLock {
            guard connections.count < 64 else { return false }
            connections[key] = connection
            return true
        }
        guard accepted else { return false }
        let stream = MacServerStream(uid: owner)
        connection.exportedInterface = NSXPCInterface(with: MacControlStream.self)
        connection.exportedObject = stream
        connection.invalidationHandler = { [weak self, stream] in
            stream.close()
            _ = self?.lock.withLock { self?.connections.removeValue(forKey: key) }
        }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        return true
    }
}

private final class MacServerStream: NSObject, MacControlStream, @unchecked Sendable {
    private let uid: uid_t
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var closed = false
    private let readQueue = DispatchQueue(label: "LuckyClash.xpc.read")
    private let writeQueue = DispatchQueue(label: "LuckyClash.xpc.write")
    init(uid: uid_t) { self.uid = uid }
    private var authorized: Bool {
        MacSessionPolicy.mayControl(owner: MacTunnelSession.owner, console: MacControlTransport.consoleUID, peer: uid)
    }
    func open(reply: @escaping (Bool) -> Void) {
        let success = lock.withLock {
            guard !closed, fd < 0, authorized,
                  let directory = try? MacTunnelSession.runtimeDirectory(),
                  let path = try? PlatformEnvironment.controlSocket(in: directory),
                  let socket = try? MacControlTransport.socket(path, bind: false) else { return false }
            fd = socket
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            return true
        }
        reply(success)
    }
    func read(reply: @escaping (Data?) -> Void) {
        readQueue.async { [self] in
            guard authorized, let socket = duplicate() else { reply(nil); return }
            defer { Darwin.close(socket) }
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = recv(socket, &buffer, buffer.count, 0)
            if count < 0 && [EAGAIN, EINTR].contains(errno) { reply(Data()); return }
            guard count > 0 else { reply(nil); return }
            reply(Data(buffer.prefix(count)))
        }
    }
    func write(_ data: Data, reply: @escaping (Bool) -> Void) {
        guard data.count <= 65536 else { reply(false); return }
        writeQueue.async { [self] in
            guard authorized, let socket = duplicate() else { reply(false); return }
            defer { Darwin.close(socket) }
            reply(MacControlTransport.writeAll(data, to: socket))
        }
    }
    private func duplicate() -> Int32? { lock.withLock { fd >= 0 ? dup(fd) : nil } }
    func close() {
        lock.withLock {
            closed = true
            if fd >= 0 { shutdown(fd, SHUT_RDWR); Darwin.close(fd); fd = -1 }
        }
    }
    deinit { close() }
}
