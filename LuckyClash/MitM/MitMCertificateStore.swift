import CryptoKit
import Foundation
import Security

/// Metadata for the locally generated ECDSA P-256 Root CA.
nonisolated struct MitMRootCAMetadata: Codable, Equatable, Sendable {
    let commonName: String
    let organization: String
    let fingerprintHex: String
    let sha256Fingerprint: String
    let createdAt: Date
    let expiresAt: Date
    let validityDays: Int

    var isExpired: Bool {
        Date() >= expiresAt
    }

    var displaySubtitle: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "\(commonName) · 有效期至 \(formatter.string(from: expiresAt))"
    }
}

/// System trust evaluation outcome for the local Root CA.
nonisolated enum MitMCATrustStatus: Equatable, Sendable {
    case notGenerated
    case trusted
    case installedNotTrusted
    case notInstalled
    case error(String)

    var title: String {
        switch self {
        case .notGenerated: "尚未生成 Root CA"
        case .trusted: "已受系统信任"
        case .installedNotTrusted: "已安装但未开启完全信任"
        case .notInstalled: "尚未安装或信任"
        case .error(let msg): "检测失败：\(msg)"
        }
    }

    var isTrusted: Bool {
        if case .trusted = self { return true }
        return false
    }
}

/// Storage abstraction so unit tests can verify Keychain attributes
/// (`ThisDeviceOnly`, `kSecAttrSynchronizable = false`) without mutating the
/// host user's login keychain.
nonisolated protocol MitMKeychainStorage: Sendable {
    func save(data: Data, account: String, accessible: CFString, synchronizable: Bool) throws
    func load(account: String) -> Data?
    func delete(account: String)
}

nonisolated final class SystemMitMKeychainStorage: MitMKeychainStorage, @unchecked Sendable {
    let service: String
    let accessGroup: String?

    init(service: String = MitMKeychainSchema.service, accessGroup: String? = MitMKeychainSchema.sharedAccessGroup) {
        self.service = service
        self.accessGroup = accessGroup
    }

    func save(data: Data, account: String, accessible: CFString, synchronizable: Bool) throws {
        delete(account: account)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: accessible,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue as Any : kCFBooleanFalse as Any,
            kSecValueData as String: data,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecMissingEntitlement, accessGroup != nil {
            query.removeValue(forKey: kSecAttrAccessGroup as String)
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw MitMCertificateStore.Failure.keychainError(status)
        }
    }

    func load(account: String) -> Data? {
        MitMKeychainSchema.readKeychainData(account: account, service: service, accessGroup: accessGroup)
    }

    func delete(account: String) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            SecItemDelete(query as CFDictionary)
            query.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        SecItemDelete(query as CFDictionary)
    }
}

/// Manages local ECDSA P-256 Root CA generation, `ThisDeviceOnly` Keychain
/// storage, dynamic leaf signing, `.mobileconfig` / `.cer` export, and
/// `SecTrustEvaluateWithError` system trust verification.
nonisolated final class MitMCertificateStore: @unchecked Sendable {
    static let rootCAValidityDays = 825
    static let defaultLeafValidityDays = 30
    static let organizationName = "LuckyClash"

    enum Failure: LocalizedError, Equatable {
        case caNotFound
        case invalidCertificateData
        case invalidPrivateKey
        case keychainError(OSStatus)
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .caNotFound: "尚未生成本地 Root CA 证书。"
            case .invalidCertificateData: "生成的 X.509 证书数据无法被系统安全框架解析。"
            case .invalidPrivateKey: "无法加载本地 CA 私钥。"
            case .keychainError(let code): "钥匙串操作失败（错误码 \(code)）。"
            case .encodingFailed: "无法编码描述文件或证书数据。"
            }
        }
    }

    struct GeneratedCA: Sendable {
        let metadata: MitMRootCAMetadata
        let certificateDER: Data
        let privateKeyPEM: String
    }

    struct GeneratedLeaf: Sendable {
        let host: String
        let certificateDER: Data
        let privateKeyPEM: String
    }

    private let keychain: any MitMKeychainStorage
    private let lock = NSLock()

    static let shared = MitMCertificateStore()

    init(keychain: any MitMKeychainStorage = SystemMitMKeychainStorage()) {
        self.keychain = keychain
    }

    // MARK: - Root CA Lifecycle

    var hasRootCA: Bool {
        keychain.load(account: MitMKeychainSchema.certificateAccount) != nil
            && keychain.load(account: MitMKeychainSchema.privateKeyAccount) != nil
    }

    func loadMetadata() -> MitMRootCAMetadata? {
        guard let data = keychain.load(account: MitMKeychainSchema.metadataAccount) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MitMRootCAMetadata.self, from: data)
    }

    func loadRootCertificateDER() -> Data? {
        keychain.load(account: MitMKeychainSchema.certificateAccount)
    }

    func loadRootCertificatePEM() -> String? {
        guard let der = loadRootCertificateDER() else { return nil }
        return MitMKeychainSchema.wrapPEM(label: "CERTIFICATE", der: der)
    }

    /// Generates a brand-new ECDSA P-256 Root CA (825 days validity, random 4-byte
    /// fingerprint in CN, `BasicConstraints: CA:TRUE, pathlen:0`, `KeyUsage: keyCertSign, cRLSign`)
    /// and stores its private key strictly with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
    /// and `kSecAttrSynchronizable = false`.
    @discardableResult
    func generateRootCA(now: Date = Date()) throws -> GeneratedCA {
        lock.lock()
        defer { lock.unlock() }

        let privateKey = P256.Signing.PrivateKey()
        let fingerprintBytes = Self.randomBytes(count: 4)
        let fingerprintHex = fingerprintBytes.map { String(format: "%02X", $0) }.joined()
        let commonName = "LuckyClash Local CA (\(fingerprintHex))"

        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(TimeInterval(Self.rootCAValidityDays) * 86_400)

        let certDER = try X509DERBuilder.buildRootCACertificate(
            commonName: commonName,
            organization: Self.organizationName,
            privateKey: privateKey,
            notBefore: notBefore,
            notAfter: notAfter
        )

        guard SecCertificateCreateWithData(nil, certDER as CFData) != nil else {
            throw Failure.invalidCertificateData
        }

        let sha256 = SHA256.hash(data: certDER).map { String(format: "%02X", $0) }.joined(separator: ":")
        let keyPEM = privateKey.pemRepresentation
        let metadata = MitMRootCAMetadata(
            commonName: commonName,
            organization: Self.organizationName,
            fingerprintHex: fingerprintHex,
            sha256Fingerprint: sha256,
            createdAt: now,
            expiresAt: notAfter,
            validityDays: Self.rootCAValidityDays
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let metadataData = try encoder.encode(metadata)

        // Strictly ThisDeviceOnly & non-synchronizable so the CA private key never leaves the device.
        try keychain.save(
            data: Data(keyPEM.utf8),
            account: MitMKeychainSchema.privateKeyAccount,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            synchronizable: false
        )
        try keychain.save(
            data: certDER,
            account: MitMKeychainSchema.certificateAccount,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            synchronizable: false
        )
        try keychain.save(
            data: metadataData,
            account: MitMKeychainSchema.metadataAccount,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            synchronizable: false
        )

        return GeneratedCA(metadata: metadata, certificateDER: certDER, privateKeyPEM: keyPEM)
    }

    func deleteRootCA() {
        lock.lock()
        defer { lock.unlock() }
        keychain.delete(account: MitMKeychainSchema.privateKeyAccount)
        keychain.delete(account: MitMKeychainSchema.certificateAccount)
        keychain.delete(account: MitMKeychainSchema.metadataAccount)
    }

    /// Generates an ephemeral leaf certificate for `host` (with accurate SAN `DNS:<host>`,
    /// default 30 days validity) signed by the stored Root CA. Never persisted to disk.
    func generateLeafCertificate(
        for host: String,
        validityDays: Int = MitMCertificateStore.defaultLeafValidityDays,
        now: Date = Date()
    ) throws -> GeneratedLeaf {
        guard let metadata = loadMetadata(),
              let caKeyData = keychain.load(account: MitMKeychainSchema.privateKeyAccount),
              let caKeyPEM = String(data: caKeyData, encoding: .utf8) else {
            throw Failure.caNotFound
        }
        let caPrivateKey: P256.Signing.PrivateKey
        do {
            caPrivateKey = try P256.Signing.PrivateKey(pemRepresentation: caKeyPEM)
        } catch {
            throw Failure.invalidPrivateKey
        }

        let leafKey = P256.Signing.PrivateKey()
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(TimeInterval(max(1, min(validityDays, 397))) * 86_400)

        let leafDER = try X509DERBuilder.buildLeafCertificate(
            host: host,
            leafPublicKey: leafKey.publicKey,
            issuerCommonName: metadata.commonName,
            issuerOrganization: metadata.organization,
            issuerPrivateKey: caPrivateKey,
            notBefore: notBefore,
            notAfter: notAfter
        )

        guard SecCertificateCreateWithData(nil, leafDER as CFData) != nil else {
            throw Failure.invalidCertificateData
        }

        return GeneratedLeaf(
            host: host,
            certificateDER: leafDER,
            privateKeyPEM: leafKey.pemRepresentation
        )
    }

    // MARK: - Exports (.cer & .mobileconfig)

    /// Exports only the PUBLIC Root CA certificate in DER `.cer` format.
    /// The private key is never exported.
    func exportCER() throws -> Data {
        guard let der = loadRootCertificateDER(), !der.isEmpty else {
            throw Failure.caNotFound
        }
        return der
    }

    /// Builds a valid Apple `.mobileconfig` profile containing ONLY the public Root CA certificate.
    func exportMobileConfig() throws -> Data {
        guard let der = loadRootCertificateDER(), let metadata = loadMetadata() else {
            throw Failure.caNotFound
        }
        let certPayloadUUID = UUID().uuidString
        let topPayloadUUID = UUID().uuidString
        let displayName = metadata.commonName
        let filename = "LuckyClash-RootCA-\(metadata.fingerprintHex).cer"

        let certPayload: [String: Any] = [
            "PayloadCertificateFileName": filename,
            "PayloadContent": der,
            "PayloadDescription": "LuckyClash 本地 MitM 根证书（私钥仅存储在本机钥匙串，绝不同步或导出）",
            "PayloadDisplayName": displayName,
            "PayloadIdentifier": "com.luckyfish.LuckyClash.mitm.ca.\(metadata.fingerprintHex)",
            "PayloadType": "com.apple.security.root",
            "PayloadUUID": certPayloadUUID,
            "PayloadVersion": 1,
        ]

        let profile: [String: Any] = [
            "PayloadContent": [certPayload],
            "PayloadDescription": "安装后请前往「设置 → 通用 → 关于本机 → 证书信任设置」开启对此根证书的完全信任。",
            "PayloadDisplayName": "LuckyClash MitM CA (\(metadata.fingerprintHex))",
            "PayloadIdentifier": "com.luckyfish.LuckyClash.mitm.profile.\(metadata.fingerprintHex)",
            "PayloadOrganization": Self.organizationName,
            "PayloadRemovalDisallowed": false,
            "PayloadType": "Configuration",
            "PayloadUUID": topPayloadUUID,
            "PayloadVersion": 1,
        ]

        do {
            return try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
        } catch {
            throw Failure.encodingFailed
        }
    }

    // MARK: - System Trust Evaluation

    /// Verifies whether the OS completely trusts leaf certificates signed by
    /// the local Root CA using `SecTrustEvaluateWithError` against the system
    /// trust store (no custom anchor override).
    func evaluateSystemTrust() -> MitMCATrustStatus {
        guard let rootDER = loadRootCertificateDER(),
              let rootCert = SecCertificateCreateWithData(nil, rootDER as CFData) else {
            return .notGenerated
        }

        let probeHost = "trust-check.luckyclash.local"
        guard let leaf = try? generateLeafCertificate(for: probeHost, validityDays: 7),
              let leafCert = SecCertificateCreateWithData(nil, leaf.certificateDER as CFData) else {
            return .error("无法生成探测叶证书")
        }

        let policy = SecPolicyCreateSSL(true, probeHost as CFString)
        var trustRef: SecTrust?
        let createStatus = SecTrustCreateWithCertificates([leafCert, rootCert] as CFArray, policy, &trustRef)
        guard createStatus == errSecSuccess, let trust = trustRef else {
            return .error("创建 SecTrust 失败（\(createStatus)）")
        }

        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            return .trusted
        }

        // Distinguish between "not installed" vs "installed but not fully trusted".
        if let cfError = error {
            let desc = (cfError as Error).localizedDescription.lowercased()
            let code = CFErrorGetCode(cfError)
            if code == Int(errSecNotTrusted) || desc.contains("not trusted") {
                return .installedNotTrusted
            }
        }
        return .notInstalled
    }

    /// Evaluates a leaf certificate explicitly anchored to our local Root CA
    /// (used for cryptographic self-verification & unit tests).
    func verifyLeafAgainstLocalRoot(_ leafDER: Data, host: String) -> Bool {
        guard let rootDER = loadRootCertificateDER(),
              let rootCert = SecCertificateCreateWithData(nil, rootDER as CFData),
              let leafCert = SecCertificateCreateWithData(nil, leafDER as CFData) else {
            return false
        }
        let policy = SecPolicyCreateSSL(true, host as CFString)
        var trustRef: SecTrust?
        guard SecTrustCreateWithCertificates([leafCert] as CFArray, policy, &trustRef) == errSecSuccess,
              let trust = trustRef else {
            return false
        }
        SecTrustSetAnchorCertificates(trust, [rootCert] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    // MARK: - Helpers

    private static func randomBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for idx in 0..<count {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes
    }
}

// MARK: - Minimal RFC 5280 ASN.1 DER X.509 v3 Builder (ECDSA P-256 + SHA-256)

nonisolated enum X509DERBuilder {
    // OIDs
    private static let oidECDSAWithSHA256: [UInt] = [1, 2, 840, 10045, 4, 3, 2]
    private static let oidECPublicKey: [UInt] = [1, 2, 840, 10045, 2, 1]
    private static let oidPrime256v1: [UInt] = [1, 2, 840, 10045, 3, 1, 7]
    private static let oidCommonName: [UInt] = [2, 5, 4, 3]
    private static let oidOrganization: [UInt] = [2, 5, 4, 10]
    private static let oidSubjectKeyIdentifier: [UInt] = [2, 5, 29, 14]
    private static let oidKeyUsage: [UInt] = [2, 5, 29, 15]
    private static let oidSubjectAltName: [UInt] = [2, 5, 29, 17]
    private static let oidBasicConstraints: [UInt] = [2, 5, 29, 19]
    private static let oidAuthorityKeyIdentifier: [UInt] = [2, 5, 29, 35]
    private static let oidExtendedKeyUsage: [UInt] = [2, 5, 29, 37]
    private static let oidServerAuth: [UInt] = [1, 3, 6, 1, 5, 5, 7, 3, 1]

    static func buildRootCACertificate(
        commonName: String,
        organization: String,
        privateKey: P256.Signing.PrivateKey,
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        let pubKeyBytes = uncompressedPoint(for: privateKey.publicKey)
        let ski = keyIdentifier(for: pubKeyBytes)
        let name = buildName(commonName: commonName, organization: organization)

        // BasicConstraints: CA:TRUE, pathLenConstraint: 0 (critical)
        let basicConstraintsValue = sequence([boolean(true), integer(0)])
        let extBasicConstraints = extensionEntry(oid: oidBasicConstraints, critical: true, value: basicConstraintsValue)

        // KeyUsage: keyCertSign (bit 5) | cRLSign (bit 6) => 0b00000110 = 0x06, 1 unused bit => 0x01, 0x06
        let keyUsageValue = bitString(Data([0x06]), unusedBits: 1)
        let extKeyUsage = extensionEntry(oid: oidKeyUsage, critical: true, value: keyUsageValue)

        // SubjectKeyIdentifier
        let extSKI = extensionEntry(oid: oidSubjectKeyIdentifier, critical: false, value: octetString(ski))

        let tbs = buildTBSCertificate(
            serial: randomSerial(),
            issuer: name,
            subject: name,
            notBefore: notBefore,
            notAfter: notAfter,
            subjectPublicKeyBytes: pubKeyBytes,
            extensions: [extBasicConstraints, extKeyUsage, extSKI]
        )

        return try sign(tbs: tbs, with: privateKey)
    }

    static func buildLeafCertificate(
        host: String,
        leafPublicKey: P256.Signing.PublicKey,
        issuerCommonName: String,
        issuerOrganization: String,
        issuerPrivateKey: P256.Signing.PrivateKey,
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        let leafPubBytes = uncompressedPoint(for: leafPublicKey)
        let issuerPubBytes = uncompressedPoint(for: issuerPrivateKey.publicKey)
        let leafSKI = keyIdentifier(for: leafPubBytes)
        let issuerAKI = keyIdentifier(for: issuerPubBytes)

        let issuerName = buildName(commonName: issuerCommonName, organization: issuerOrganization)
        let subjectName = buildName(commonName: host, organization: issuerOrganization)

        // BasicConstraints: CA:FALSE (critical)
        let extBasicConstraints = extensionEntry(oid: oidBasicConstraints, critical: true, value: sequence([]))

        // KeyUsage: digitalSignature (bit 0 => 0x80, 7 unused bits)
        let extKeyUsage = extensionEntry(oid: oidKeyUsage, critical: true, value: bitString(Data([0x80]), unusedBits: 7))

        // ExtendedKeyUsage: id-kp-serverAuth
        let extEKU = extensionEntry(oid: oidExtendedKeyUsage, critical: false, value: sequence([oid(oidServerAuth)]))

        // SubjectAltName: dNSName [2] IMPLICIT IA5String
        let sanEntry = tagged(tag: 0x82, content: Data(host.utf8))
        let extSAN = extensionEntry(oid: oidSubjectAltName, critical: false, value: sequence([sanEntry]))

        // SubjectKeyIdentifier & AuthorityKeyIdentifier
        let extSKI = extensionEntry(oid: oidSubjectKeyIdentifier, critical: false, value: octetString(leafSKI))
        let akiValue = sequence([tagged(tag: 0x80, content: issuerAKI)])
        let extAKI = extensionEntry(oid: oidAuthorityKeyIdentifier, critical: false, value: akiValue)

        let tbs = buildTBSCertificate(
            serial: randomSerial(),
            issuer: issuerName,
            subject: subjectName,
            notBefore: notBefore,
            notAfter: notAfter,
            subjectPublicKeyBytes: leafPubBytes,
            extensions: [extBasicConstraints, extKeyUsage, extEKU, extSAN, extSKI, extAKI]
        )

        return try sign(tbs: tbs, with: issuerPrivateKey)
    }

    // MARK: - TBS & Signing

    private static func buildTBSCertificate(
        serial: Data,
        issuer: Data,
        subject: Data,
        notBefore: Date,
        notAfter: Date,
        subjectPublicKeyBytes: Data,
        extensions: [Data]
    ) -> Data {
        let version = explicitTag(0, content: integer(2)) // v3
        let sigAlg = sequence([oid(oidECDSAWithSHA256)])
        let validity = sequence([time(notBefore), time(notAfter)])
        let spki = sequence([
            sequence([oid(oidECPublicKey), oid(oidPrime256v1)]),
            bitString(subjectPublicKeyBytes, unusedBits: 0),
        ])
        let extBlock = explicitTag(3, content: sequence(extensions))
        return sequence([version, integerBytes(serial), sigAlg, issuer, validity, subject, spki, extBlock])
    }

    private static func sign(tbs: Data, with privateKey: P256.Signing.PrivateKey) throws -> Data {
        let signature = try privateKey.signature(for: tbs).derRepresentation
        let sigAlg = sequence([oid(oidECDSAWithSHA256)])
        return sequence([tbs, sigAlg, bitString(signature, unusedBits: 0)])
    }

    private static func uncompressedPoint(for publicKey: P256.Signing.PublicKey) -> Data {
        var bytes = Data([0x04])
        bytes.append(publicKey.rawRepresentation)
        return bytes
    }

    private static func keyIdentifier(for publicKeyBytes: Data) -> Data {
        Data(SHA256.hash(data: publicKeyBytes).prefix(20))
    }

    private static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F
        if bytes[0] == 0 { bytes[0] = 0x01 }
        return Data(bytes)
    }

    private static func buildName(commonName: String, organization: String) -> Data {
        let orgAttr = set([sequence([oid(oidOrganization), utf8String(organization)])])
        let cnAttr = set([sequence([oid(oidCommonName), utf8String(commonName)])])
        return sequence([orgAttr, cnAttr])
    }

    private static func extensionEntry(oid oidValue: [UInt], critical: Bool, value: Data) -> Data {
        var parts = [oid(oidValue)]
        if critical {
            parts.append(boolean(true))
        }
        parts.append(octetString(value))
        return sequence(parts)
    }

    // MARK: - DER Primitives

    private static func tlv(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let length = content.count
        if length < 0x80 {
            out.append(UInt8(length))
        } else {
            var lenBytes: [UInt8] = []
            var remaining = length
            while remaining > 0 {
                lenBytes.insert(UInt8(remaining & 0xFF), at: 0)
                remaining >>= 8
            }
            out.append(UInt8(0x80 | lenBytes.count))
            out.append(contentsOf: lenBytes)
        }
        out.append(content)
        return out
    }

    private static func sequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return tlv(tag: 0x30, content: body)
    }

    private static func set(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return tlv(tag: 0x31, content: body)
    }

    private static func explicitTag(_ number: UInt8, content: Data) -> Data {
        tlv(tag: 0xA0 | number, content: content)
    }

    private static func tagged(tag: UInt8, content: Data) -> Data {
        tlv(tag: tag, content: content)
    }

    private static func boolean(_ value: Bool) -> Data {
        tlv(tag: 0x01, content: Data([value ? 0xFF : 0x00]))
    }

    private static func integer(_ value: UInt8) -> Data {
        tlv(tag: 0x02, content: Data([value]))
    }

    private static func integerBytes(_ bytes: Data) -> Data {
        var trimmed = bytes
        while trimmed.count > 1 && trimmed[trimmed.startIndex] == 0x00 && (trimmed[trimmed.index(after: trimmed.startIndex)] & 0x80) == 0 {
            trimmed.removeFirst()
        }
        if let first = trimmed.first, first & 0x80 != 0 {
            trimmed.insert(0x00, at: 0)
        }
        return tlv(tag: 0x02, content: trimmed)
    }

    private static func bitString(_ bytes: Data, unusedBits: UInt8) -> Data {
        var content = Data([unusedBits])
        content.append(bytes)
        return tlv(tag: 0x03, content: content)
    }

    private static func octetString(_ bytes: Data) -> Data {
        tlv(tag: 0x04, content: bytes)
    }

    private static func utf8String(_ string: String) -> Data {
        tlv(tag: 0x0C, content: Data(string.utf8))
    }

    private static func oid(_ components: [UInt]) -> Data {
        precondition(components.count >= 2)
        var bytes = Data([UInt8(components[0] * 40 + components[1])])
        for value in components.dropFirst(2) {
            if value < 128 {
                bytes.append(UInt8(value))
            } else {
                var encoded: [UInt8] = [UInt8(value & 0x7F)]
                var remaining = value >> 7
                while remaining > 0 {
                    encoded.insert(UInt8((remaining & 0x7F) | 0x80), at: 0)
                    remaining >>= 7
                }
                bytes.append(contentsOf: encoded)
            }
        }
        return tlv(tag: 0x06, content: bytes)
    }

    private static func time(_ date: Date) -> Data {
        let calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        let comps = calendar.dateComponents(in: utc, from: date)
        let year = comps.year ?? 2026
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = utc
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if year >= 1950 && year <= 2049 {
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(tag: 0x17, content: Data(formatter.string(from: date).utf8)) // UTCTime
        } else {
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            return tlv(tag: 0x18, content: Data(formatter.string(from: date).utf8)) // GeneralizedTime
        }
    }
}
