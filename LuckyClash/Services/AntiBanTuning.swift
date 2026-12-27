import Foundation

/// AI services whose domains can be pinned to a single static outbound node via
/// prepend rules so auto-switching groups never cause mid-session IP hops.
nonisolated enum AIServiceGroup: String, CaseIterable, Identifiable, Sendable {
    case claude
    case chatGPT
    case gemini
    case cursor

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude（Anthropic）"
        case .chatGPT: "ChatGPT / OpenAI"
        case .gemini: "Google Gemini"
        case .cursor: "Cursor"
        }
    }

    var domains: [String] {
        switch self {
        case .claude:
            ["claude.ai", "anthropic.com", "claude.com", "claudeusercontent.com"]
        case .chatGPT:
            ["openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com", "sora.com"]
        case .gemini:
            ["gemini.google.com", "generativelanguage.googleapis.com", "aistudio.google.com"]
        case .cursor:
            ["cursor.sh", "cursor.com", "cursor-cdn.com"]
        }
    }
}

/// Curated encrypted DNS presets that prevent plaintext ISP DNS leaks.
nonisolated enum AntiBanDNSPreset: String, CaseIterable, Identifiable, Sendable {
    case keepConfig
    case cloudflareDoH
    case googleDoH
    case mixedDoH

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keepConfig: "保留配置原有上游"
        case .cloudflareDoH: "Cloudflare DoH（推荐）"
        case .googleDoH: "Google DoH"
        case .mixedDoH: "Cloudflare + Google 双 DoH"
        }
    }

    var nameservers: [String]? {
        switch self {
        case .keepConfig: nil
        case .cloudflareDoH: ["https://1.1.1.1/dns-query", "https://1.0.0.1/dns-query"]
        case .googleDoH: ["https://8.8.8.8/dns-query", "https://8.8.4.4/dns-query"]
        case .mixedDoH: ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"]
        }
    }

    static func detect(from nameservers: [String]?) -> AntiBanDNSPreset {
        guard let nameservers else { return .keepConfig }
        for preset in [AntiBanDNSPreset.cloudflareDoH, .googleDoH, .mixedDoH] {
            if preset.nameservers == nameservers { return preset }
        }
        return .keepConfig
    }
}

/// Editable snapshot of all anti-ban tuning knobs that map cleanly onto
/// `ConfigurationOverrides` and `TunnelNetworkOptions` without clobbering
/// user-authored custom rules.
nonisolated struct AntiBanTuningState: Equatable, Sendable {
    var blockIPv6Leak: Bool
    var hardenDNS: Bool
    var dnsPreset: AntiBanDNSPreset
    var enableSniffer: Bool
    var blockQUIC: Bool
    var blockSTUNLeak: Bool
    /// Maps each AI service group to a pinned static proxy node name.
    /// Absent or empty means "follow default profile rules".
    var pinnedNodes: [AIServiceGroup: String]

    var hasAnyPinnedNode: Bool {
        pinnedNodes.values.contains { !$0.isEmpty }
    }
}

nonisolated enum AntiBanTuning {
    static let quicRejectRule = "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"
    static let stunRejectRules = [
        "AND,((NETWORK,UDP),(DST-PORT,3478)),REJECT",
        "AND,((NETWORK,UDP),(DST-PORT,19302)),REJECT",
        "DOMAIN-KEYWORD,stun,REJECT"
    ]
    /// Domestic direct resolvers used for `dns.proxy-server-nameserver` so that
    /// `dns.respect-rules: true` can always resolve proxy node hostnames without
    /// a chicken-and-egg DNS deadlock.
    static let directProxyServerNameservers = [
        "223.5.5.5",
        "119.29.29.29",
        "https://dns.alidns.com/dns-query"
    ]

    static func isBlockingQUIC(in overrides: ConfigurationOverrides) -> Bool {
        overrides.prependRules.contains { normalizeRule($0) == normalizeRule(quicRejectRule) }
    }

    static func isBlockingSTUN(in overrides: ConfigurationOverrides) -> Bool {
        let normalized = Set(overrides.prependRules.map(normalizeRule))
        return stunRejectRules.allSatisfy { normalized.contains(normalizeRule($0)) }
    }

    static func hasSafeDNSHardening(in overrides: ConfigurationOverrides) -> Bool {
        overrides.dnsMode == .fakeIP
            && overrides.dnsRespectRules == true
            && !(overrides.proxyServerNameservers ?? []).isEmpty
            && AntiBanDNSPreset.detect(from: overrides.nameservers) == .keepConfig
    }

    static func readState(
        overrides: ConfigurationOverrides,
        tunnel: TunnelRiskSnapshot
    ) -> AntiBanTuningState {
        let ipv6Blocked = tunnel.ipv6Mode == "disabled"
            && tunnel.queryMode == "ipv4-only"
            && overrides.dnsIPv6 == false
        let dnsHardened = hasSafeDNSHardening(in: overrides)
        let preset = AntiBanDNSPreset.detect(from: overrides.fallback)
        let sniffer = overrides.sniffer == true
        let quic = isBlockingQUIC(in: overrides)
        let stun = isBlockingSTUN(in: overrides)

        var pinned: [AIServiceGroup: String] = [:]
        for group in AIServiceGroup.allCases {
            if let node = pinnedNode(for: group, in: overrides.prependRules) {
                pinned[group] = node
            }
        }

        return AntiBanTuningState(
            blockIPv6Leak: ipv6Blocked,
            hardenDNS: dnsHardened,
            dnsPreset: preset,
            enableSniffer: sniffer,
            blockQUIC: quic,
            blockSTUNLeak: stun,
            pinnedNodes: pinned
        )
    }

    /// Produces an updated `ConfigurationOverrides` while preserving every
    /// unrelated override field and every user-authored prepend rule.
    static func apply(
        _ state: AntiBanTuningState,
        to base: ConfigurationOverrides
    ) -> ConfigurationOverrides {
        var next = base

        // IPv6 DNS flag
        if state.blockIPv6Leak {
            next.dnsIPv6 = false
        } else if next.dnsIPv6 == false {
            next.dnsIPv6 = nil
        }

        // Clean up any foreign DoH preset previously written to `nameservers`,
        // which can deadlock proxy-node resolution on mainland networks.
        if AntiBanDNSPreset.detect(from: next.nameservers) != .keepConfig {
            next.nameservers = nil
        }

        // DNS hardening: pair `respect-rules: true` with domestic
        // `proxy-server-nameserver` and place foreign encrypted DoH in `fallback`.
        if state.hardenDNS {
            next.dnsMode = .fakeIP
            next.dnsRespectRules = true
            next.proxyServerNameservers = directProxyServerNameservers
            if let servers = state.dnsPreset.nameservers {
                next.fallback = servers
            } else if AntiBanDNSPreset.detect(from: next.fallback) != .keepConfig {
                next.fallback = nil
            }
        } else {
            if next.dnsMode == .fakeIP { next.dnsMode = nil }
            if next.dnsRespectRules == true { next.dnsRespectRules = nil }
            if next.proxyServerNameservers == directProxyServerNameservers {
                next.proxyServerNameservers = nil
            }
            if AntiBanDNSPreset.detect(from: next.fallback) != .keepConfig {
                next.fallback = nil
            }
        }

        // Sniffer
        if state.enableSniffer {
            next.sniffer = true
        } else if next.sniffer == true {
            next.sniffer = nil
        }

        // Managed prepend rules (QUIC + STUN + AI service pins)
        let managedDomains = Set(AIServiceGroup.allCases.flatMap(\.domains).map { $0.lowercased() })
        let managedStaticRules = Set(([quicRejectRule] + stunRejectRules).map(normalizeRule))
        let preserved = next.prependRules.filter { rule in
            if managedStaticRules.contains(normalizeRule(rule)) { return false }
            if let parsed = parseDomainSuffixRule(rule), managedDomains.contains(parsed.domain) {
                return false
            }
            return true
        }

        var managed: [String] = []
        if state.blockQUIC {
            managed.append(quicRejectRule)
        }
        if state.blockSTUNLeak {
            managed.append(contentsOf: stunRejectRules)
        }
        for group in AIServiceGroup.allCases {
            guard let node = state.pinnedNodes[group]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !node.isEmpty else { continue }
            for domain in group.domains {
                managed.append("DOMAIN-SUFFIX,\(domain),\(node)")
            }
        }
        next.prependRules = managed + preserved
        return next
    }

    /// Applies TUN-level IPv6 leak settings to UserDefaults and reports whether
    /// any TUN setting changed (which requires reconnecting the VPN).
    @discardableResult
    static func applyTunnelOptions(
        _ state: AntiBanTuningState,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let currentIPv6 = defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) ?? "config"
        let currentQuery = defaults.string(forKey: TunnelNetworkOptions.queryMode) ?? "config"

        let targetIPv6 = state.blockIPv6Leak ? "disabled" : (currentIPv6 == "disabled" ? "config" : currentIPv6)
        let targetQuery = state.blockIPv6Leak ? "ipv4-only" : (currentQuery == "ipv4-only" ? "config" : currentQuery)

        let changed = (targetIPv6 != currentIPv6) || (targetQuery != currentQuery)
        if changed {
            defaults.set(targetIPv6, forKey: TunnelNetworkOptions.ipv6Mode)
            defaults.set(targetQuery, forKey: TunnelNetworkOptions.queryMode)
        }
        return changed
    }

    static func recommended(from current: AntiBanTuningState) -> AntiBanTuningState {
        var next = current
        next.blockIPv6Leak = true
        next.hardenDNS = true
        if next.dnsPreset == .keepConfig {
            next.dnsPreset = .cloudflareDoH
        }
        next.enableSniffer = true
        next.blockQUIC = true
        next.blockSTUNLeak = true
        return next
    }

    /// Returns a copy of `global` with any AI service node-pinning rules removed.
    /// Pinning rules reference profile-specific node names and must never live
    /// in global overrides, otherwise switching to another profile crashes Clash.
    static func stripAIPinningRules(from global: ConfigurationOverrides) -> ConfigurationOverrides {
        let managedDomains = Set(AIServiceGroup.allCases.flatMap(\.domains).map { $0.lowercased() })
        var next = global
        next.prependRules = next.prependRules.filter { rule in
            guard let parsed = parseDomainSuffixRule(rule) else { return true }
            return !managedDomains.contains(parsed.domain)
        }
        return next
    }

    static func hasAIPinningRules(in overrides: ConfigurationOverrides) -> Bool {
        let managedDomains = Set(AIServiceGroup.allCases.flatMap(\.domains).map { $0.lowercased() })
        return overrides.prependRules.contains { rule in
            guard let parsed = parseDomainSuffixRule(rule) else { return false }
            return managedDomains.contains(parsed.domain)
        }
    }

    /// Common subscription metadata placeholder node names (traffic remaining,
    /// expiry date, website banners) that are not real proxy servers.
    private static let infoNodeKeywords = [
        "剩余流量", "套餐到期", "到期时间", "距离下次重置", "下次重置", "流量重置",
        "过期时间", "官网", "网址", "公告", "客服", "群组", "频道", "续费",
        "traffic", "expire", "remaining", "reset", "website"
    ]

    static func isInformationalNodeName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return infoNodeKeywords.contains { lower.contains($0) }
    }

    /// Returns candidate static proxy node names from a profile, excluding
    /// dynamic auto-switching strategy groups and subscription info banners.
    static func staticNodeNames(for profile: Profile?) -> [String] {
        guard let profile else { return [] }
        let dynamicGroups = Set(
            (profile.clashGroups ?? [])
                .filter {
                    let kind = $0.type.lowercased()
                    return ["url-test", "urltest", "load-balance", "loadbalance", "fallback"].contains(kind)
                }
                .map(\.name)
        )
        var seen: Set<String> = []
        var names: [String] = []
        for node in profile.nodes {
            let trimmed = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  node.type?.lowercased() != "auto",
                  !dynamicGroups.contains(trimmed),
                  !isInformationalNodeName(trimmed),
                  seen.insert(trimmed).inserted else { continue }
            names.append(trimmed)
        }
        return names
    }

    /// Picks the best default static node for quick pinning: prefers the
    /// profile's currently selected node if it is a valid static node.
    static func preferredStaticNode(for profile: Profile?) -> String? {
        let candidates = staticNodeNames(for: profile)
        if let selected = profile?.selectedOutboundName, candidates.contains(selected) {
            return selected
        }
        if let selected = profile?.selectedNode?.name, candidates.contains(selected) {
            return selected
        }
        return candidates.first
    }

    private static func pinnedNode(for group: AIServiceGroup, in rules: [String]) -> String? {
        let domains = Set(group.domains.map { $0.lowercased() })
        for rule in rules {
            guard let parsed = parseDomainSuffixRule(rule),
                  domains.contains(parsed.domain),
                  !parsed.target.isEmpty else { continue }
            return parsed.target
        }
        return nil
    }

    private static func parseDomainSuffixRule(_ rule: String) -> (domain: String, target: String)? {
        let parts = rule.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count >= 3,
              parts[0].uppercased() == "DOMAIN-SUFFIX",
              !parts[1].isEmpty,
              !parts[2].isEmpty else { return nil }
        return (parts[1].lowercased(), parts[2])
    }

    private static func normalizeRule(_ rule: String) -> String {
        rule.replacingOccurrences(of: " ", with: "").uppercased()
    }
}
