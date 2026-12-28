import Foundation

/// Protects certificate-pinned and security-critical hosts (Apple ID, iCloud,
/// Apple PCC, banking & payment endpoints) from MitM interception, validates
/// MitM hostname patterns (rejecting bare `*`), and tracks TLS `bad_certificate` /
/// `unknown_ca` alerts for automatic circuit-breaking bypass.
nonisolated final class PinningGuard: @unchecked Sendable {
    static let defaultFailureThreshold = 2
    static let defaultFailureWindowSeconds: TimeInterval = 300

    /// High-risk and strongly certificate-pinned domains that MUST NEVER be
    /// decrypted by MitM even if a user or third-party module requests them.
    static let builtInProtectedPatterns: [String] = [
        // Apple ID / Auth / iCloud / Pay / Private Cloud Compute (PCC)
        "appleid.apple.com",
        "gsa.apple.com",
        "idmsa.apple.com",
        "auth.apple.com",
        "account.apple.com",
        "apple-cloudkit.com",
        "*.apple-cloudkit.com",
        "gateway.icloud.com",
        "setup.icloud.com",
        "mask.icloud.com",
        "mask-h2.icloud.com",
        "apple-relay.cloudflare.com",
        "apple-relay.fastly-edge.com",
        "private-cloud-compute.apple.com",
        "*.pcc.apple.com",
        "ocsp.apple.com",
        "ocsp2.apple.com",
        "valid.apple.com",
        "mesu.apple.com",
        "gdmf.apple.com",
        "smp-device-content.apple.com",
        "wallet.apple.com",
        // Banking & Payment services
        "*.alipay.com",
        "*.alipayobjects.com",
        "*.tenpay.com",
        "pay.weixin.qq.com",
        "*.unionpay.com",
        "*.95516.com",
        "*.icbc.com.cn",
        "*.cmbchina.com",
        "*.ccb.com",
        "*.boc.cn",
        "*.abchina.com",
        "*.bankcomm.com",
        "*.psbc.com",
        "*.paypal.com",
        "*.stripe.com",
        "*.chase.com",
        "*.bankofamerica.com",
        "*.wellsfargo.com",
        "*.citibank.com",
    ]

    /// Known Apple Intelligence / PCC pinned endpoints highlighted in the
    /// Apple Intelligence / ChatGPT setup assistant.
    static let applePinnedProtectionHosts: [String] = [
        "appleid.apple.com",
        "gsa.apple.com",
        "idmsa.apple.com",
        "gateway.icloud.com",
        "mask.icloud.com",
        "mask-h2.icloud.com",
        "private-cloud-compute.apple.com",
        "*.pcc.apple.com",
        "ocsp.apple.com",
        "ocsp2.apple.com",
    ]

    enum HostnameValidationResult: Equatable, Sendable {
        case valid(normalized: String, isExclusion: Bool)
        case rejected(reason: String)
    }

    struct FailureRecord: Codable, Equatable, Sendable {
        let host: String
        var timestamps: [Date]
        var lastReason: String
        var autoBypassed: Bool
    }

    private let lock = NSLock()
    private let failureThreshold: Int
    private let failureWindowSeconds: TimeInterval
    private var records: [String: FailureRecord] = [:]
    private var bypassedHosts: Set<String> = []

    init(
        initialBypassedHosts: [String] = [],
        failureThreshold: Int = PinningGuard.defaultFailureThreshold,
        failureWindowSeconds: TimeInterval = PinningGuard.defaultFailureWindowSeconds
    ) {
        self.failureThreshold = max(1, failureThreshold)
        self.failureWindowSeconds = max(10, failureWindowSeconds)
        self.bypassedHosts = Set(initialBypassedHosts.map(Self.normalizeHost))
    }

    // MARK: - Hostname Validation & Matching

    /// Validates a single MitM hostname entry. Explicitly rejects bare `*`,
    /// `*.*`, and overly broad single-label wildcards like `*.com`.
    static func validateHostnamePattern(_ raw: String) -> HostnameValidationResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            return .rejected(reason: "域名不能为空")
        }

        let isExclusion = trimmed.hasPrefix("-")
        let body = isExclusion ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed
        guard !body.isEmpty else {
            return .rejected(reason: "排除域名不能为空")
        }

        // Explicitly reject bare wildcard or catch-all patterns.
        if body == "*" || body == "*.*" || body == ".*" || body == "all" {
            return .rejected(reason: "禁止配置全局通配符 \"*\"，为防止破坏银行/系统服务与触发内存上限，请指定具体二级或三级域名。")
        }

        // Strip optional :port suffix for validation.
        let hostPart: String
        if let colonIndex = body.lastIndex(of: ":"), !body.contains("]") {
            let portPart = body[body.index(after: colonIndex)...]
            guard let port = Int(portPart), (1...65535).contains(port) else {
                return .rejected(reason: "端口号无效：\(body)")
            }
            hostPart = String(body[..<colonIndex])
        } else {
            hostPart = body
        }

        if hostPart == "*" || hostPart == "*.*" || hostPart.hasSuffix(".*") {
            return .rejected(reason: "禁止使用宽泛通配符 \"\(body)\"，请指定明确域名后缀。")
        }

        if hostPart.hasPrefix("*.") {
            let suffix = String(hostPart.dropFirst(2))
            let labels = suffix.split(separator: ".")
            // Reject single-TLD wildcards like "*.com", "*.cn", "*.net"
            guard labels.count >= 2, labels.allSatisfy({ isValidDomainLabel($0) }) else {
                return .rejected(reason: "通配符 \"\(body)\" 范围过宽，至少需指定二级域名（如 *.example.com）。")
            }
        } else {
            guard !hostPart.contains("*") else {
                return .rejected(reason: "仅支持前缀通配符（如 *.example.com），不支持中间通配符：\(body)")
            }
            let labels = hostPart.split(separator: ".")
            guard labels.count >= 2, labels.allSatisfy({ isValidDomainLabel($0) }) else {
                return .rejected(reason: "请输入有效的域名（如 api.example.com）：\(body)")
            }
        }

        let normalized = isExclusion ? "-\(body)" : body
        return .valid(normalized: normalized, isExclusion: isExclusion)
    }

    static func isBuiltInProtected(host: String) -> Bool {
        let normalized = normalizeHost(host)
        return builtInProtectedPatterns.contains { matches(host: normalized, pattern: $0) }
    }

    static func matches(host rawHost: String, pattern rawPattern: String) -> Bool {
        let host = normalizeHost(rawHost)
        var pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if pattern.hasPrefix("-") {
            pattern.removeFirst()
        }
        if let colonIndex = pattern.lastIndex(of: ":"), !pattern.contains("]") {
            pattern = String(pattern[..<colonIndex])
        }
        guard !host.isEmpty, !pattern.isEmpty, pattern != "*" else { return false }

        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            return host == suffix || host.hasSuffix("." + suffix)
        }
        return host == pattern
    }

    static func normalizeHost(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        if let colonIndex = value.lastIndex(of: ":"), !value.contains("]") {
            value = String(value[..<colonIndex])
        }
        return value
    }

    // MARK: - Pinning Alert Recording & Circuit Breaker

    /// Returns `true` if `reason` indicates client-side TLS certificate rejection
    /// characteristic of certificate pinning (`bad_certificate` / `unknown_ca`).
    static func isPinningAlertReason(_ reason: String) -> Bool {
        let lower = reason.lowercased()
        return lower.contains("bad_certificate")
            || lower.contains("bad certificate")
            || lower.contains("unknown_ca")
            || lower.contains("unknown ca")
            || lower.contains("unknown certificate authority")
            || lower.contains("certificate_unknown")
            || lower.contains("certificate unknown")
            || lower.contains("handshake failure")
    }

    /// Records a TLS certificate rejection event for `host`.
    /// Returns `true` if this event newly triggered automatic pinning bypass.
    @discardableResult
    func recordTLSFailure(
        host rawHost: String,
        reason: String,
        autoBypassEnabled: Bool = true,
        at now: Date = Date()
    ) -> Bool {
        let host = Self.normalizeHost(rawHost)
        guard !host.isEmpty, Self.isPinningAlertReason(reason) else {
            return false
        }

        lock.lock()
        defer { lock.unlock() }

        let cutoff = now.addingTimeInterval(-failureWindowSeconds)
        var record = records[host] ?? FailureRecord(host: host, timestamps: [], lastReason: reason, autoBypassed: bypassedHosts.contains(host))
        record.timestamps = record.timestamps.filter { $0 >= cutoff }
        record.timestamps.append(now)
        record.lastReason = reason

        var newlyBypassed = false
        if autoBypassEnabled && record.timestamps.count >= failureThreshold && !bypassedHosts.contains(host) {
            bypassedHosts.insert(host)
            record.autoBypassed = true
            newlyBypassed = true
        }
        records[host] = record
        return newlyBypassed
    }

    func isBypassed(host rawHost: String) -> Bool {
        let host = Self.normalizeHost(rawHost)
        if Self.isBuiltInProtected(host: host) {
            return true
        }
        return lock.withLock { bypassedHosts.contains(host) }
    }

    func allBypassedHosts() -> [String] {
        lock.withLock { bypassedHosts.sorted() }
    }

    func allFailureRecords() -> [FailureRecord] {
        lock.withLock { records.values.sorted { $0.host < $1.host } }
    }

    func addBypass(host rawHost: String) {
        let host = Self.normalizeHost(rawHost)
        guard !host.isEmpty else { return }
        lock.withLock { _ = bypassedHosts.insert(host) }
    }

    func removeBypass(host rawHost: String) {
        let host = Self.normalizeHost(rawHost)
        lock.withLock {
            bypassedHosts.remove(host)
            records[host]?.autoBypassed = false
            records[host]?.timestamps.removeAll()
        }
    }

    func syncBypassedHosts(_ hosts: [String]) {
        lock.withLock {
            bypassedHosts = Set(hosts.map(Self.normalizeHost).filter { !$0.isEmpty })
        }
    }

    /// Evaluates whether a host should be intercepted given a whitelist/exclude list.
    func shouldIntercept(host rawHost: String, configuredHostnames: [String]) -> Bool {
        let host = Self.normalizeHost(rawHost)
        guard !host.isEmpty else { return false }

        // 1. Built-in high-risk protection & automatic pinning circuit breaker always win.
        if isBypassed(host: host) {
            return false
        }

        // 2. Explicit user/module exclusions (`-sub.example.com`) override positive matches.
        for entry in configuredHostnames {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("-"), Self.matches(host: host, pattern: trimmed) {
                return false
            }
        }

        // 3. Positive whitelist match required (never default-open).
        for entry in configuredHostnames {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { continue }
            guard case .valid = Self.validateHostnamePattern(trimmed) else { continue }
            if Self.matches(host: host, pattern: trimmed) {
                return true
            }
        }
        return false
    }

    private static func isValidDomainLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty, label.count <= 63 else { return false }
        guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
        return label.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
        }
    }
}
