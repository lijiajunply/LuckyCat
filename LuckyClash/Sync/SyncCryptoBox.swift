import CryptoKit
import Foundation
import Security

nonisolated enum SyncCryptoError: LocalizedError, Equatable, Sendable {
    case passphraseRequired
    case invalidPassphrase
    case keychainUnavailable(OSStatus)
    case corruptedData
    case compressionFailed
    case payloadTooLarge
    case cryptographyFailed

    var errorDescription: String? {
        switch self {
        case .passphraseRequired: "云端数据已使用自定义口令加密，请输入同步口令以解锁。"
        case .invalidPassphrase: "同步口令不正确或数据已被篡改。"
        case .keychainUnavailable(let status): "无法访问钥匙串（错误码 \(status)）。"
        case .corruptedData: "云端加密数据格式无效或已损坏。"
        case .compressionFailed: "配置文件压缩或解压失败。"
        case .payloadTooLarge: "配置内容超出同步大小上限（8 MB）。"
        case .cryptographyFailed: "加密或解密过程失败。"
        }
    }
}

/// Abstract Keychain storage so unit tests can run fully in memory without
/// mutating the host machine's Keychain.
nonisolated protocol SyncKeyStore: Sendable {
    func load(account: String, synchronizable: Bool) throws -> Data?
    func save(_ data: Data, account: String, synchronizable: Bool) throws
    func delete(account: String, synchronizable: Bool) throws
}

nonisolated final class KeychainSyncKeyStore: SyncKeyStore {
    private let service: String

    init(service: String = "com.luckyfish.LuckyClash.CloudSync") {
        self.service = service
    }

    func load(account: String, synchronizable: Bool) throws -> Data? {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        if synchronizable {
            query[kSecAttrSynchronizable] = kCFBooleanTrue
        } else {
            query[kSecAttrSynchronizable] = kCFBooleanFalse
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw SyncCryptoError.keychainUnavailable(status)
        }
        return result as? Data
    }

    func save(_ data: Data, account: String, synchronizable: Bool) throws {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        ]
        let updateAttributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw SyncCryptoError.keychainUnavailable(updateStatus)
        }
        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SyncCryptoError.keychainUnavailable(addStatus)
        }
    }

    func delete(account: String, synchronizable: Bool) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SyncCryptoError.keychainUnavailable(status)
        }
    }
}

nonisolated final class InMemorySyncKeyStore: SyncKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    private func storageKey(account: String, synchronizable: Bool) -> String {
        "\(synchronizable ? "sync" : "local"):\(account)"
    }

    func load(account: String, synchronizable: Bool) throws -> Data? {
        lock.withLock { storage[storageKey(account: account, synchronizable: synchronizable)] }
    }

    func save(_ data: Data, account: String, synchronizable: Bool) throws {
        lock.withLock { storage[storageKey(account: account, synchronizable: synchronizable)] = data }
    }

    func delete(account: String, synchronizable: Bool) throws {
        _ = lock.withLock { storage.removeValue(forKey: storageKey(account: account, synchronizable: synchronizable)) }
    }
}

/// Handles LZFSE compression + AES-256-GCM authenticated encryption for iCloud Sync.
/// Binary envelope layout:
/// - Bytes 0..3: Magic "LCSY"
/// - Byte 4: Format version (1)
/// - Byte 5: Mode (0 = none, 1 = keychain, 2 = passphrase)
/// - Byte 6: Flags (bit 0 = LZFSE compressed)
/// - Byte 7: Reserved (0)
/// - Body:
///   - mode 0: raw (or LZFSE-compressed) payload
///   - mode 1: AES-GCM combined (12-byte nonce + ciphertext + 16-byte tag)
///   - mode 2: 16-byte PBKDF2 salt + 4-byte big-endian rounds + AES-GCM combined
nonisolated final class SyncCryptoBox: Sendable {
    private static let magic: [UInt8] = [0x4C, 0x43, 0x53, 0x59] // "LCSY"
    private static let envelopeVersion: UInt8 = 1
    private static let headerLength = 8
    private static let saltLength = 16
    private static let pbkdf2Rounds: UInt32 = 210_000
    private static let masterKeyAccount = "SyncMasterKey"
    private static let passphraseAccount = "SyncPassphrase"
    static let maximumPlaintextBytes = ClashImport.maximumBytes // 8 MB

    private let keyStore: any SyncKeyStore

    init(keyStore: any SyncKeyStore = KeychainSyncKeyStore()) {
        self.keyStore = keyStore
    }

    // MARK: - Async Off-MainActor Helpers

    @concurrent func loadOrCreateMasterKeyAsync() async throws -> SymmetricKey {
        try loadOrCreateMasterKey()
    }

    @concurrent func rotateMasterKeyAsync() async throws -> SymmetricKey {
        try rotateMasterKey()
    }

    @concurrent func sealAsync(
        _ plaintext: Data,
        mode: SyncEncryptionMode,
        compress: Bool = false,
        passphraseOverride: String? = nil
    ) async throws -> Data {
        try seal(plaintext, mode: mode, compress: compress, passphraseOverride: passphraseOverride)
    }

    @concurrent func openAsync(
        _ encoded: Data,
        expectedMode: SyncEncryptionMode? = nil,
        passphraseOverride: String? = nil
    ) async throws -> Data {
        try open(encoded, expectedMode: expectedMode, passphraseOverride: passphraseOverride)
    }

    @concurrent static func sha256HexAsync(_ data: Data) async -> String {
        sha256Hex(data)
    }

    @concurrent static func sha256HexAsync(parts: [Data]) async -> String {
        sha256Hex(parts: parts)
    }

    // MARK: - Key & Passphrase Management

    func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let existing = try keyStore.load(account: Self.masterKeyAccount, synchronizable: true),
           existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        let generated = SymmetricKey(size: .bits256)
        let raw = generated.withUnsafeBytes { Data($0) }
        try keyStore.save(raw, account: Self.masterKeyAccount, synchronizable: true)
        return generated
    }

    func rotateMasterKey() throws -> SymmetricKey {
        let generated = SymmetricKey(size: .bits256)
        let raw = generated.withUnsafeBytes { Data($0) }
        try keyStore.save(raw, account: Self.masterKeyAccount, synchronizable: true)
        return generated
    }

    func savePassphrase(_ passphrase: String) throws {
        guard !passphrase.isEmpty else { throw SyncCryptoError.passphraseRequired }
        try keyStore.save(Data(passphrase.utf8), account: Self.passphraseAccount, synchronizable: false)
    }

    func loadPassphrase() throws -> String? {
        guard let data = try keyStore.load(account: Self.passphraseAccount, synchronizable: false),
              let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            return nil
        }
        return value
    }

    func clearPassphrase() throws {
        try keyStore.delete(account: Self.passphraseAccount, synchronizable: false)
    }

    func hasPassphrase() -> Bool {
        (try? loadPassphrase()) != nil
    }

    // MARK: - Seal & Open

    func seal(_ plaintext: Data, mode: SyncEncryptionMode, compress: Bool = false, passphraseOverride: String? = nil) throws -> Data {
        guard plaintext.count <= Self.maximumPlaintextBytes else {
            throw SyncCryptoError.payloadTooLarge
        }

        let body: Data
        let isCompressed: Bool
        if compress && !plaintext.isEmpty {
            let compressed = try Self.compressLZFSE(plaintext)
            if compressed.count < plaintext.count {
                body = compressed
                isCompressed = true
            } else {
                body = plaintext
                isCompressed = false
            }
        } else {
            body = plaintext
            isCompressed = false
        }

        let modeByte: UInt8
        let payload: Data
        switch mode {
        case .none:
            modeByte = 0
            payload = body
        case .iCloudKeychain:
            modeByte = 1
            let key = try loadOrCreateMasterKey()
            guard let combined = try AES.GCM.seal(body, using: key).combined else {
                throw SyncCryptoError.cryptographyFailed
            }
            payload = combined
        case .passphrase:
            modeByte = 2
            let secret = try passphraseOverride ?? loadPassphrase()
            guard let secret, !secret.isEmpty else {
                throw SyncCryptoError.passphraseRequired
            }
            var salt = Data(count: Self.saltLength)
            let randomStatus = salt.withUnsafeMutableBytes { bytes in
                SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
            }
            guard randomStatus == errSecSuccess else {
                throw SyncCryptoError.cryptographyFailed
            }
            let key: SymmetricKey
            do {
                key = try BackupEncryption.deriveKey(password: secret, salt: salt, rounds: Self.pbkdf2Rounds)
            } catch {
                throw SyncCryptoError.cryptographyFailed
            }
            guard let combined = try AES.GCM.seal(body, using: key).combined else {
                throw SyncCryptoError.cryptographyFailed
            }
            var roundsBigEndian = Self.pbkdf2Rounds.bigEndian
            var packed = Data(capacity: Self.saltLength + 4 + combined.count)
            packed.append(salt)
            withUnsafeBytes(of: &roundsBigEndian) { packed.append(contentsOf: $0) }
            packed.append(combined)
            payload = packed
        }

        var output = Data(capacity: Self.headerLength + payload.count)
        output.append(contentsOf: Self.magic)
        output.append(Self.envelopeVersion)
        output.append(modeByte)
        output.append(isCompressed ? 0x01 : 0x00)
        output.append(0x00)
        output.append(payload)
        return output
    }

    func open(_ encoded: Data, expectedMode: SyncEncryptionMode? = nil, passphraseOverride: String? = nil) throws -> Data {
        guard encoded.count >= Self.headerLength else {
            throw SyncCryptoError.corruptedData
        }
        let header = [UInt8](encoded.prefix(Self.headerLength))
        guard Array(header[0..<4]) == Self.magic, header[4] == Self.envelopeVersion else {
            throw SyncCryptoError.corruptedData
        }
        let mode: SyncEncryptionMode
        switch header[5] {
        case 0: mode = .none
        case 1: mode = .iCloudKeychain
        case 2: mode = .passphrase
        default: throw SyncCryptoError.corruptedData
        }
        if let expectedMode, expectedMode != mode {
            throw SyncCryptoError.corruptedData
        }
        let isCompressed = (header[6] & 0x01) != 0
        let payload = encoded.dropFirst(Self.headerLength)

        let decrypted: Data
        switch mode {
        case .none:
            decrypted = Data(payload)
        case .iCloudKeychain:
            guard let rawKey = try keyStore.load(account: Self.masterKeyAccount, synchronizable: true),
                  rawKey.count == 32 else {
                throw SyncCryptoError.keychainUnavailable(errSecItemNotFound)
            }
            let key = SymmetricKey(data: rawKey)
            do {
                let sealedBox = try AES.GCM.SealedBox(combined: payload)
                decrypted = try AES.GCM.open(sealedBox, using: key)
            } catch {
                throw SyncCryptoError.corruptedData
            }
        case .passphrase:
            let secret = try passphraseOverride ?? loadPassphrase()
            guard let secret, !secret.isEmpty else {
                throw SyncCryptoError.passphraseRequired
            }
            guard payload.count > Self.saltLength + 4 + 28 else {
                throw SyncCryptoError.corruptedData
            }
            let saltStart = payload.startIndex
            let saltEnd = payload.index(saltStart, offsetBy: Self.saltLength)
            let roundsEnd = payload.index(saltEnd, offsetBy: 4)
            let salt = Data(payload[saltStart..<saltEnd])
            var roundsBigEndian: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &roundsBigEndian) { dest in
                payload[saltEnd..<roundsEnd].copyBytes(to: dest)
            }
            let rounds = UInt32(bigEndian: roundsBigEndian)
            guard rounds >= 100_000, rounds <= 1_000_000 else {
                throw SyncCryptoError.corruptedData
            }
            let combined = payload[roundsEnd...]
            do {
                let key = try BackupEncryption.deriveKey(password: secret, salt: salt, rounds: rounds)
                let sealedBox = try AES.GCM.SealedBox(combined: combined)
                decrypted = try AES.GCM.open(sealedBox, using: key)
            } catch {
                throw SyncCryptoError.invalidPassphrase
            }
        }

        let plaintext: Data
        if isCompressed {
            plaintext = try Self.decompressLZFSE(decrypted, maxBytes: Self.maximumPlaintextBytes)
        } else {
            plaintext = decrypted
        }
        guard plaintext.count <= Self.maximumPlaintextBytes else {
            throw SyncCryptoError.payloadTooLarge
        }
        return plaintext
    }

    // MARK: - LZFSE Compression & SHA-256

    static func compressLZFSE(_ data: Data) throws -> Data {
        do {
            return try (data as NSData).compressed(using: .lzfse) as Data
        } catch {
            throw SyncCryptoError.compressionFailed
        }
    }

    static func decompressLZFSE(_ data: Data, maxBytes: Int = maximumPlaintextBytes) throws -> Data {
        do {
            let decompressed = try (data as NSData).decompressed(using: .lzfse) as Data
            guard decompressed.count <= maxBytes else {
                throw SyncCryptoError.payloadTooLarge
            }
            return decompressed
        } catch let error as SyncCryptoError {
            throw error
        } catch {
            throw SyncCryptoError.compressionFailed
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(parts: [Data]) -> String {
        var hasher = SHA256()
        for part in parts {
            var count = UInt64(part.count).bigEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: part)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
