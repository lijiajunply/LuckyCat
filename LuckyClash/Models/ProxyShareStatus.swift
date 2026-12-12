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
