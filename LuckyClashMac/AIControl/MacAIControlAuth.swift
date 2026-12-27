#if os(macOS)
import Foundation
import Security

nonisolated enum MacAIControlAuth {
    private static let service = "com.luckyfish.LuckyClashMac.AIControl"
    private static let account = "mcp-bearer-token"

    /// Predictable, short user-private socket path (well below sun_path's 104-byte limit).
    static var defaultSocketPath: String {
        if PlatformEnvironment.isTesting {
            return PlatformEnvironment.applicationSupportDirectory
                .appending(path: "ai.sock").path
        }
        let caches = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Caches/com.luckyfish.LuckyClashMac", directoryHint: .isDirectory)
        return caches.appending(path: "ai.sock").path
    }

    static func loadOrCreateToken() -> String {
        if let existing = loadToken(), !existing.isEmpty {
            return existing
        }
        let generated = generateRandomToken()
        saveToken(generated)
        return generated
    }

    static func rotateToken() -> String {
        let generated = generateRandomToken()
        saveToken(generated)
        return generated
    }

    static func loadToken() -> String? {
        if PlatformEnvironment.isTesting {
            return UserDefaults.standard.string(forKey: "aiControl.testToken")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func saveToken(_ token: String) {
        if PlatformEnvironment.isTesting {
            UserDefaults.standard.set(token, forKey: "aiControl.testToken")
            return
        }
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    static func mcpConfigJSON(binaryPath: String, token: String, socketPath: String) -> String {
        let payload: [String: Any] = [
            "mcpServers": [
                "luckyclash": [
                    "command": binaryPath,
                    "env": [
                        "LUCKYCLASH_MCP_TOKEN": token,
                        "LUCKYCLASH_MCP_SOCKET": socketPath
                    ]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func generateRandomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
#endif
