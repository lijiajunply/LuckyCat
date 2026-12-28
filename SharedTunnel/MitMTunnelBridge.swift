import Foundation
import Security

/// Wire-format compiled MitM configuration snapshot shared between the main app
/// and the PacketTunnel / System Extension / macOS local engine.
nonisolated struct MitMCompiledSnapshot: Codable, Equatable, Sendable {
    struct URLRewriteRule: Codable, Equatable, Sendable {
        let id: String
        let pattern: String
        let replacement: String
        let action: String // 302, 307, reject, reject-200, reject-img, reject-dict, reject-array, header
        let moduleName: String?
    }

    struct HeaderRewriteRule: Codable, Equatable, Sendable {
        let id: String
        let scope: String // http-request, http-response
        let pattern: String
        let action: String // header-add, header-replace, header-replace-regex, header-del
        let headerName: String
        let matchValue: String?
        let replacementValue: String?
        let moduleName: String?
    }

    struct MapLocalRule: Codable, Equatable, Sendable {
        let id: String
        let pattern: String
        let dataType: String // text, base64
        let data: String
        let statusCode: Int
        let headers: [String: String]
        let moduleName: String?
    }

    struct ScriptRule: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let type: String // http-request, http-response, generic
        let pattern: String
        let requiresBody: Bool
        let binaryBodyMode: Bool
        let maxSize: Int
        let timeoutSeconds: Double
        let scriptPath: String?
        let inlineScript: String?
        let argument: String
        let moduleID: String
        let moduleName: String
    }

    var enabled: Bool
    var captureTraffic: Bool
    var hostnames: [String]
    var excludedHostnames: [String]
    var skipServerCertVerify: Bool
    var urlRewrites: [URLRewriteRule]
    var headerRewrites: [HeaderRewriteRule]
    var mapLocals: [MapLocalRule]
    var scripts: [ScriptRule]
    var updatedAt: Date

    static let disabled = MitMCompiledSnapshot(
        enabled: false,
        captureTraffic: false,
        hostnames: [],
        excludedHostnames: [],
        skipServerCertVerify: false,
        urlRewrites: [],
        headerRewrites: [],
        mapLocals: [],
        scripts: [],
        updatedAt: Date(timeIntervalSince1970: 0)
    )
}

/// Captured HTTP transaction payload transferred from the tunnel to the app.
nonisolated struct MitMTunnelTransaction: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let method: String
    let url: String
    let host: String
    let statusCode: Int?
    let durationMs: Int
    let outbound: String
    let matchedRewrite: String?
    let matchedScript: String?
    let requestHeaders: [String: String]
    let responseHeaders: [String: String]
    let requestBodyPreview: Data?
    let responseBodyPreview: Data?
}

/// Pinning alert emitted by the Go TLS MitM interceptor when a client rejects
/// our dynamically signed certificate (`bad_certificate` / `unknown_ca`).
nonisolated struct MitMPinningEvent: Codable, Equatable, Sendable {
    let host: String
    let reason: String
    let timestamp: Date
}

/// Script execution log emitted by `JSScriptRuntime` inside the tunnel or app.
nonisolated struct MitMScriptLogEvent: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let moduleName: String
    let scriptName: String
    let level: String
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        moduleName: String,
        scriptName: String,
        level: String = "info",
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.moduleName = moduleName
        self.scriptName = scriptName
        self.level = level
        self.message = message
    }
}

/// Shared App-Group persistence for compiled MitM snapshots & cached remote scripts.
nonisolated enum MitMTunnelStore {
    static let maximumSnapshotBytes = 2 * 1024 * 1024
    static let maximumScriptBytes = 512 * 1024

    static func saveSnapshot(_ snapshot: MitMCompiledSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        guard data.count <= maximumSnapshotBytes else {
            throw PrototypeError.profileStorage
        }
        try PlatformEnvironment.write(data, to: try snapshotURL())
    }

    static func loadSnapshot() -> MitMCompiledSnapshot? {
        guard let url = try? snapshotURL(),
              let data = try? PlatformEnvironment.read(url, maximumBytes: maximumSnapshotBytes) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MitMCompiledSnapshot.self, from: data)
    }

    static func removeSnapshot() {
        if let url = try? snapshotURL() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func saveScriptBody(_ source: String, key: String) throws {
        let data = Data(source.utf8)
        guard data.count <= maximumScriptBytes else {
            throw PrototypeError.profileStorage
        }
        let url = try scriptFileURL(for: key)
        try PlatformEnvironment.write(data, to: url)
    }

    static func loadScriptBody(key: String) -> String? {
        guard let url = try? scriptFileURL(for: key),
              let data = try? PlatformEnvironment.read(url, maximumBytes: maximumScriptBytes) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func mitmDirectory() throws -> URL {
        let root = try PlatformEnvironment.sharedContainer()
        let dir = root.appending(path: "MitM", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(dir)
        return dir
    }

    private static func snapshotURL() throws -> URL {
        try mitmDirectory().appending(path: "snapshot.json")
    }

    private static func scriptFileURL(for key: String) throws -> URL {
        let dir = try mitmDirectory().appending(path: "Scripts", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(dir)
        let safeName = key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        let filename = String(safeName.prefix(80)) + ".js"
        return dir.appending(path: filename)
    }
}

/// Shared Keychain coordinates for the local device-only MitM Root CA.
/// Strictly `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and
/// `kSecAttrSynchronizable = false` so the private key NEVER leaves the device
/// via iCloud Keychain, backups, or exports.
nonisolated enum MitMKeychainSchema {
    static let service = "com.luckyfish.LuckyClash.MitMRootCA"
    static let privateKeyAccount = "root-ca-private-key-pem"
    static let certificateAccount = "root-ca-certificate-der"
    static let metadataAccount = "root-ca-metadata-json"

    static var sharedAccessGroup: String? {
        if PlatformEnvironment.isTesting {
            return nil
        }
        #if os(macOS)
        return "8G4H6J3XHN.com.luckyfish.LuckyClashMac.Credentials"
        #else
        #if targetEnvironment(simulator)
        return nil
        #else
        return "8G4H6J3XHN.com.luckyfish.LuckyClash.WireGuardPrototype"
        #endif
        #endif
    }

    static func readKeychainData(account: String, service: String = Self.service, accessGroup: String? = Self.sharedAccessGroup) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return data
        }
        // Fallback without access group when running unsigned/local builds.
        if accessGroup != nil {
            query.removeValue(forKey: kSecAttrAccessGroup as String)
            result = nil
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data {
                return data
            }
        }
        return nil
    }

    /// Reads the Root CA certificate (PEM) and private key (PEM) for the Go TLS
    /// engine inside the tunnel or local core.
    static func loadRootCAPEMPair(service: String = Self.service, accessGroup: String? = Self.sharedAccessGroup) -> (certPEM: String, keyPEM: String)? {
        guard let certDER = readKeychainData(account: certificateAccount, service: service, accessGroup: accessGroup),
              let keyPEMData = readKeychainData(account: privateKeyAccount, service: service, accessGroup: accessGroup),
              let keyPEM = String(data: keyPEMData, encoding: .utf8),
              !certDER.isEmpty, !keyPEM.isEmpty else {
            return nil
        }
        let certPEM = wrapPEM(label: "CERTIFICATE", der: certDER)
        return (certPEM, keyPEM)
    }

    static func wrapPEM(label: String, der: Data) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }
}

/// App message protocol for hot-reloading MitM snapshots and polling captured
/// transactions / pinning events from the running PacketTunnel without restart.
nonisolated enum TunnelMitMMessage {
    static let version = 1
    static let maximumBytes = 256 * 1024

    enum Action: String, Codable, Sendable {
        case reloadSnapshot
        case drainEvents
        case clearCache
    }

    struct Request: Codable, Sendable {
        let version: Int
        let id: UUID
        let action: Action
    }

    struct Reply: Codable, Sendable {
        let version: Int
        let id: UUID
        let applied: Bool
        let message: String?
        let transactions: [MitMTunnelTransaction]?
        let pinningEvents: [MitMPinningEvent]?
        let scriptLogs: [MitMScriptLogEvent]?
    }
}

/// Header & payload redaction shared across app UI, tunnel logs, and MCP.
nonisolated enum MitMHeaderRedactor {
    static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "set-cookie",
        "x-api-key",
        "x-auth-token",
        "x-csrf-token",
        "x-xsrf-token",
        "x-session-token",
        "api-key",
        "openai-api-key",
        "anthropic-api-key",
    ]

    static func isSensitiveHeader(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if sensitiveHeaderNames.contains(lower) {
            return true
        }
        return lower.contains("token") || lower.contains("secret") || lower.contains("password") || lower.contains("cookie")
    }

    static func maskedValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else { return "••••••••" }
        if let space = trimmed.firstIndex(of: " "),
           trimmed[..<space].lowercased() == "bearer" || trimmed[..<space].lowercased() == "basic" {
            let prefix = String(trimmed[...space])
            let remainder = String(trimmed[trimmed.index(after: space)...])
            let lead = remainder.prefix(4)
            return "\(prefix)\(lead)••••••"
        }
        return "\(trimmed.prefix(4))••••••"
    }

    static func redactHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(headers.count)
        for (key, value) in headers {
            result[key] = isSensitiveHeader(key) ? maskedValue(value) : value
        }
        return result
    }
}
