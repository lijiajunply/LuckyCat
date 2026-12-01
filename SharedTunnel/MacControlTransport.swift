#if os(macOS)
import Foundation
import Darwin
import SystemConfiguration

@objc nonisolated protocol MacControlStream {
    func open(reply: @escaping (Bool) -> Void)
    func read(reply: @escaping (Data?) -> Void)
    func write(_ data: Data, reply: @escaping (Bool) -> Void)
    func close()
}

nonisolated enum MacControlTransport {
    static var serviceName: String {
        Bundle.main.object(forInfoDictionaryKey: "LuckyClashMachService") as? String
            ?? "8G4H6J3XHN.com.luckyfish.LuckyClashMac.control"
    }
    static func requirement(identifier: String) -> String {
        let team = Bundle.main.object(forInfoDictionaryKey: "LuckyClashTeamIdentifier") as? String ?? "8G4H6J3XHN"
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
    static var consoleUID: uid_t? {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid >= 501 else { return nil }
        return uid
    }

    static func socket(_ path: String, bind: Bool) throws -> Int32 {
        guard path.utf8.count < 104 else { throw PrototypeError.sharedContainerUnavailable }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PrototypeError.sharedContainerUnavailable }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: Array(path.utf8) + [0])
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind ? Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    : Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { Darwin.close(fd); throw PrototypeError.sharedContainerUnavailable }
        return fd
    }

    static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.send(fd, base.advanced(by: offset), buffer.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
#endif
