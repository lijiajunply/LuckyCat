import Darwin
import Foundation

nonisolated enum ProxyShareFailure {
    static func startMessage(for error: Error, port: Int) -> String {
        let message = error.localizedDescription
        if message.contains("clash: proxy-share port \(port) is unavailable") {
            return "无法使用共享端口 \(port)，可能已被占用。请更换端口后重试。"
        }
        return message
    }
}

enum ProxyShareCredentials {
    static func validUsername(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 &&
        value.trimmingCharacters(in: .whitespacesAndNewlines) == value &&
        !value.contains(":") && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func validPassword(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) &&
        value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

nonisolated struct LANInterface: Identifiable, Equatable, Sendable {
    let name: String
    let address: String

    var id: String { "\(name):\(address)" }

    var displayLabel: String {
        if name == "en0" {
            return "Wi-Fi / 主网卡 (\(name))"
        }
        if name.hasPrefix("en") {
            return "以太网 / 接口 (\(name))"
        }
        return name
    }
}

nonisolated struct LANInterfaceCandidate: Equatable, Sendable {
    let name: String
    let address: String
    let flags: UInt32
    let family: UInt8
}

nonisolated enum LANInterfaceEnumerator {
    private static let excludedPrefixes = ["utun", "lo", "bridge", "awdl", "llw"]

    static func activeIPv4Interfaces() -> [LANInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var candidates: [LANInterfaceCandidate] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            guard let address = item.ifa_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else { continue }
            candidates.append(
                LANInterfaceCandidate(
                    name: String(cString: item.ifa_name),
                    address: String(cString: host),
                    flags: item.ifa_flags,
                    family: address.pointee.sa_family
                )
            )
        }
        return filterAndSort(candidates)
    }

    static func filterAndSort(_ candidates: [LANInterfaceCandidate]) -> [LANInterface] {
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        let loopbackFlag = UInt32(IFF_LOOPBACK)

        var seen = Set<String>()
        let filtered = candidates.compactMap { candidate -> LANInterface? in
            guard candidate.family == UInt8(AF_INET) else { return nil }
            guard (candidate.flags & requiredFlags) == requiredFlags else { return nil }
            guard (candidate.flags & loopbackFlag) == 0 else { return nil }
            guard !excludedPrefixes.contains(where: { candidate.name.hasPrefix($0) }) else { return nil }
            guard !candidate.address.isEmpty, !candidate.address.hasPrefix("169.254.") else { return nil }
            let key = "\(candidate.name):\(candidate.address)"
            guard seen.insert(key).inserted else { return nil }
            return LANInterface(name: candidate.name, address: candidate.address)
        }

        return filtered.sorted { lhs, rhs in
            let lhsRank = interfaceSortKey(lhs.name)
            let rhsRank = interfaceSortKey(rhs.name)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.address < rhs.address
        }
    }

    private static func interfaceSortKey(_ name: String) -> (Int, Int, String) {
        if name.hasPrefix("en"), let index = Int(name.dropFirst(2)) {
            return (0, index, name)
        }
        return (1, Int.max, name)
    }
}

nonisolated enum ProxyShareShellCommand {
    /// RFC 3986 unreserved characters safe in URL userinfo without percent-encoding.
    private static let userInfoAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func percentEncodeCredential(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: userInfoAllowed) ?? value
    }

    static func exportCommand(
        host: String,
        port: Int,
        username: String? = nil,
        password: String? = nil
    ) -> String {
        let authority: String
        if let username, !username.isEmpty, let password, !password.isEmpty {
            let encodedUser = percentEncodeCredential(username)
            let encodedPass = percentEncodeCredential(password)
            authority = "\(encodedUser):\(encodedPass)@\(host):\(port)"
        } else {
            authority = "\(host):\(port)"
        }
        return "export https_proxy=http://\(authority) http_proxy=http://\(authority) all_proxy=socks5://\(authority)"
    }
}

nonisolated struct ProxyShareStatus: Decodable, Sendable {
    let enabled: Bool
    let port: Int
    let protocols: [String]
    let authenticationRequired: Bool

    private enum CodingKeys: String, CodingKey {
        case enabled, port, protocols, authenticationRequired
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        if enabled {
            port = try values.decode(Int.self, forKey: .port)
            protocols = try values.decode([String].self, forKey: .protocols)
            authenticationRequired = try values.decode(Bool.self, forKey: .authenticationRequired)
        } else {
            port = try values.decodeIfPresent(Int.self, forKey: .port) ?? 0
            protocols = try values.decodeIfPresent([String].self, forKey: .protocols) ?? []
            authenticationRequired = try values.decodeIfPresent(Bool.self, forKey: .authenticationRequired) ?? false
        }
    }
}
