#if os(macOS)
import Foundation
import Darwin

/// Adapts the unmodified SDK's Unix socket API to signed, user-scoped XPC streams.
/// Only this unprivileged app's private socket is exposed to the SDK.
nonisolated final class MacControlRelay: @unchecked Sendable {
    static let shared = MacControlRelay()
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var path: String?
    private let queue = DispatchQueue(label: "LuckyClash.relay.accept")
    private var clients: [UUID: MacRelayClient] = [:]

    func socketPath() -> String? {
        lock.withLock {
            if let path { return path }
            do {
                let root = try PlatformEnvironment.sharedContainer().appending(path: "rc", directoryHint: .isDirectory)
                try PlatformEnvironment.privateDirectory(root)
                let path = try PlatformEnvironment.controlSocket(in: root)
                unlink(path)
                let fd = try MacControlTransport.socket(path, bind: true)
                guard listen(fd, 16) == 0 else { Darwin.close(fd); return nil }
                chmod(path, 0o600)
                listener = fd
                self.path = path
                queue.async { [weak self] in self?.acceptClients(fd) }
                return path
            } catch { return nil }
        }
    }

    private func acceptClients(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            var peer: pid_t = 0
            var size = socklen_t(MemoryLayout.size(ofValue: peer))
            // Only this process's SDK may use the relay; otherwise any same-user
            // process could borrow the app's signature to reach the privileged service.
            guard getsockopt(fd, 0, LOCAL_PEERPID, &peer, &size) == 0, peer == getpid() else {
                Darwin.close(fd)
                continue
            }
            let id = UUID()
            let client = MacRelayClient(fd: fd) { [weak self] in
                _ = self?.lock.withLock { self?.clients.removeValue(forKey: id) }
            }
            let accepted = lock.withLock {
                guard clients.count < 64 else { return false }
                clients[id] = client
                return true
            }
            if accepted { client.start() } else { client.close() }
        }
    }
    func closeClients() {
        let current = lock.withLock { let values = Array(clients.values); clients.removeAll(); return values }
        current.forEach { $0.close() }
    }
}

nonisolated private final class MacRelayClient: @unchecked Sendable {
    private let fd: Int32
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var closed = false
    private let onClose: @Sendable () -> Void
    private let outgoing = DispatchQueue(label: "LuckyClash.relay.out")
    private let incoming = DispatchQueue(label: "LuckyClash.relay.in")
    init(fd: Int32, onClose: @escaping @Sendable () -> Void) {
        self.fd = fd
        self.onClose = onClose
        connection = NSXPCConnection(machServiceName: MacControlTransport.serviceName, options: .privileged)
        connection.setCodeSigningRequirement(MacControlTransport.requirement(identifier: PlatformEnvironment.providerIdentifier))
        connection.remoteObjectInterface = NSXPCInterface(with: MacControlStream.self)
    }
    private var remote: MacControlStream? {
        connection.remoteObjectProxyWithErrorHandler { [weak self] _ in self?.close() } as? MacControlStream
    }
    func start() {
        connection.invalidationHandler = { [weak self] in self?.close() }
        connection.interruptionHandler = { [weak self] in self?.close() }
        connection.resume()
        remote?.open { [weak self] success in
            guard let self else { return }
            guard success else { self.close(); return }
            self.outgoing.async { self.sendNext() }
            self.incoming.async { self.readNext() }
        }
    }
    private func sendNext() {
        guard let socket = duplicate() else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = recv(socket, &buffer, buffer.count, 0)
        Darwin.close(socket)
        if count < 0 && errno == EINTR { outgoing.async { self.sendNext() }; return }
        guard count > 0 else { close(); return }
        remote?.write(Data(buffer.prefix(count))) { [weak self] success in
            guard let self else { return }
            if success { self.outgoing.async { self.sendNext() } } else { self.close() }
        }
    }
    private func readNext() {
        guard !lock.withLock({ closed }) else { return }
        remote?.read { [weak self] data in
            guard let self else { return }
            self.incoming.async {
                guard let data, data.count <= 65536, let socket = self.duplicate() else { self.close(); return }
                let success = MacControlTransport.writeAll(data, to: socket)
                Darwin.close(socket)
                if success { self.readNext() } else { self.close() }
            }
        }
    }
    private func duplicate() -> Int32? { lock.withLock { closed ? nil : dup(fd) } }
    func close() {
        let changed = lock.withLock {
            guard !closed else { return false }
            closed = true
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            return true
        }
        if changed { connection.invalidate(); onClose() }
    }
    deinit { close() }
}
#endif
