import Clash
import Foundation
import Network
import Observation

/// Snapshot of a single Cloudflare trace endpoint (IPv4-only, IPv6-only, or per-domain).
nonisolated struct TraceEndpointReport: Equatable, Sendable {
    let ip: String
    let countryCode: String?
    let warp: String?
    let tls: String?

    var isIPv6: Bool {
        IPv6Address(ip) != nil
    }
}

/// Per-domain exit probe for major AI domains to detect split routing
/// (e.g. `claude.ai` exiting via TW IPv4 while `api.anthropic.com` exits via JP IPv6).
nonisolated enum AIDomainEndpoint: String, CaseIterable, Identifiable, Sendable {
    case claudeWeb = "claude.ai"
    case anthropicAPI = "api.anthropic.com"
    case claudePlatform = "platform.claude.com"
    case chatGPTWeb = "chatgpt.com"

    var id: String { rawValue }

    var isAnthropic: Bool {
        switch self {
        case .claudeWeb, .anthropicAPI, .claudePlatform: true
        case .chatGPTWeb: false
        }
    }

    var traceURL: URL {
        URL(string: "https://\(rawValue)/cdn-cgi/trace")!
    }
}

/// DNS recursive resolver egress info reported by edns.ip-api.com.
nonisolated struct DNSResolverReport: Equatable, Sendable {
    let ip: String
    let geo: String
}

/// Domestic STUN probe result to detect WebRTC / UDP STUN real-IP leaks.
nonisolated struct STUNLeakReport: Equatable, Sendable {
    let server: String
    let externalIP: String?
    let blocked: Bool
}

/// Result of probing both IPv4 and IPv6 egress paths, per-domain AI exits,
/// DNS resolver egress, and domestic STUN leak paths.
nonisolated struct DualStackReport: Equatable, Sendable {
    let ipv4: TraceEndpointReport?
    let ipv6: TraceEndpointReport?
    var domainExits: [AIDomainEndpoint: TraceEndpointReport] = [:]
    var dnsResolver: DNSResolverReport? = nil
    var domesticSTUN: STUNLeakReport? = nil
    let checkedAt: Date

    /// Distinct exit IPs observed across Anthropic domains (`claude.ai`, `api.anthropic.com`, `platform.claude.com`).
    var anthropicDistinctIPs: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for endpoint in AIDomainEndpoint.allCases where endpoint.isAnthropic {
            guard let ip = domainExits[endpoint]?.ip, seen.insert(ip).inserted else { continue }
            ordered.append(ip)
        }
        return ordered
    }

    var hasAnthropicSplitExit: Bool {
        anthropicDistinctIPs.count >= 2
    }

    var hasAnthropicRegionSplit: Bool {
        let regions = Set(
            AIDomainEndpoint.allCases
                .filter(\.isAnthropic)
                .compactMap { domainExits[$0]?.countryCode }
        )
        return regions.count >= 2
    }

    var hasIPv6Leak: Bool {
        guard let ipv6 else { return false }
        if let v6Code = ipv6.countryCode, ServiceTarget.aiRestrictedRegions.contains(v6Code) {
            // IPv6 exits from a restricted region while IPv4 is either absent
            // or exits from a different, supported region.
            if let v4Code = ipv4?.countryCode, v4Code != v6Code {
                return true
            }
        }
        return false
    }

    var hasRegionMismatch: Bool {
        guard let v4 = ipv4?.countryCode, let v6 = ipv6?.countryCode else { return false }
        return v4 != v6
    }
}

nonisolated enum DualStackProbe {
    static let ipv4TraceURL = URL(string: "https://1.1.1.1/cdn-cgi/trace")!
    static let ipv6TraceURL = URL(string: "https://[2606:4700:4700::1111]/cdn-cgi/trace")!
    static let ednsURL = URL(string: "https://edns.ip-api.com/json")!
    static let domesticSTUNServer = "stun.miwifi.com:3478"

    static func checkIPv6Leak() async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        async let v4 = fetchTrace(url: ipv4TraceURL, session: session)
        async let v6 = fetchTrace(url: ipv6TraceURL, session: session)
        return await DualStackReport(ipv4: v4, ipv6: v6, checkedAt: .now).hasIPv6Leak
    }

    static func check() async -> DualStackReport {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        async let v4 = fetchTrace(url: ipv4TraceURL, session: session)
        async let v6 = fetchTrace(url: ipv6TraceURL, session: session)
        async let domainExits = fetchDomainExits(session: session)
        async let dnsResolver = fetchDNSResolver(session: session)
        async let stun = probeDomesticSTUN(server: domesticSTUNServer)

        return await DualStackReport(
            ipv4: v4,
            ipv6: v6,
            domainExits: domainExits,
            dnsResolver: dnsResolver,
            domesticSTUN: stun,
            checkedAt: .now
        )
    }

    static func parseDNSResolver(_ data: Data) -> DNSResolverReport? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dns = root["dns"] as? [String: Any],
              let ip = (dns["ip"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty else { return nil }
        let geo = (dns["geo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DNSResolverReport(ip: ip, geo: geo)
    }

    static func extractIP(fromExternalAddr addr: String) -> String? {
        let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("["), let end = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<end])
            return IPv6Address(host) != nil ? host : nil
        }
        if IPv4Address(trimmed) != nil || IPv6Address(trimmed) != nil {
            return trimmed
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            if IPv4Address(host) != nil { return host }
        }
        return nil
    }

    private static func fetchDomainExits(session: URLSession) async -> [AIDomainEndpoint: TraceEndpointReport] {
        await withTaskGroup(of: (AIDomainEndpoint, TraceEndpointReport?).self) { group in
            for endpoint in AIDomainEndpoint.allCases {
                group.addTask {
                    (endpoint, await fetchTrace(url: endpoint.traceURL, session: session))
                }
            }
            var result: [AIDomainEndpoint: TraceEndpointReport] = [:]
            for await (endpoint, trace) in group {
                if let trace { result[endpoint] = trace }
            }
            return result
        }
    }

    private static func fetchDNSResolver(session: URLSession) async -> DNSResolverReport? {
        do {
            var request = URLRequest(url: ednsURL, timeoutInterval: 6)
            request.setValue("LuckyClash/1.0", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return parseDNSResolver(data)
        } catch {
            return nil
        }
    }

    private static func probeDomesticSTUN(server: String) async -> STUNLeakReport? {
        guard let test = ClashNewSTUNTest() else { return nil }
        return await withCheckedContinuation { continuation in
            let bridge = STUNProbeBridge(server: server, test: test, continuation: continuation)
            bridge.start()
        }
    }

    static func parseTrace(_ body: String) -> TraceEndpointReport? {
        var fields: [String: String] = [:]
        for line in body.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            fields[String(parts[0])] = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let ip = fields["ip"], !ip.isEmpty else { return nil }
        let loc = fields["loc"].flatMap { $0.count == 2 ? $0.uppercased() : nil }
        return TraceEndpointReport(ip: ip, countryCode: loc, warp: fields["warp"], tls: fields["tls"])
    }

    private static func fetchTrace(url: URL, session: URLSession) async -> TraceEndpointReport? {
        do {
            var request = URLRequest(url: url, timeoutInterval: 6)
            request.setValue("LuckyClash/1.0", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return parseTrace(String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }
}

/// Inputs describing the local TUN/profile routing state for risk auditing.
nonisolated struct TunnelRiskSnapshot: Equatable, Sendable {
    var ipv6Mode: String
    var queryMode: String
    var bypassPrivate: Bool

    static func current(defaults: UserDefaults = .standard) -> TunnelRiskSnapshot {
        TunnelRiskSnapshot(
            ipv6Mode: defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) ?? "config",
            queryMode: defaults.string(forKey: TunnelNetworkOptions.queryMode) ?? "config",
            bypassPrivate: defaults.bool(forKey: TunnelNetworkOptions.bypassPrivate)
        )
    }
}

nonisolated struct ProfileRiskSnapshot: Equatable, Sendable {
    var trafficMode: TrafficMode
    var activeGroupName: String?
    var activeGroupType: String?
    var hasFixedMember: Bool

    var usesDynamicSwitching: Bool {
        guard trafficMode == .rule, !hasFixedMember else { return false }
        let normalized = activeGroupType?.lowercased() ?? ""
        return ["url-test", "urltest", "load-balance", "loadbalance", "fallback"].contains(normalized)
    }
}

nonisolated enum RiskSeverity: Int, Comparable, Sendable {
    case safe = 0
    case advisory = 1
    case warning = 2
    case critical = 3

    static func < (lhs: RiskSeverity, rhs: RiskSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var title: String {
        switch self {
        case .safe: "良好"
        case .advisory: "可优化"
        case .warning: "中风险"
        case .critical: "高风险"
        }
    }
}

nonisolated enum RiskRemediation: String, Equatable, Sendable {
    case blockIPv6Leak
    case hardenDNS
    case enableSniffer
    case blockSTUNLeak
    case pinAINodes
}

nonisolated struct RiskFinding: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let severity: RiskSeverity
    let remediation: RiskRemediation?
}

nonisolated struct BanRiskAssessment: Equatable, Sendable {
    nonisolated enum Level: String, Equatable, Sendable {
        case low
        case medium
        case high

        var title: String {
            switch self {
            case .low: "低风险"
            case .medium: "需留意"
            case .high: "高风险"
            }
        }
    }

    let level: Level
    let score: Int
    let summary: String
    let findings: [RiskFinding]

    var actionableRemediations: [RiskRemediation] {
        var seen: Set<RiskRemediation> = []
        return findings.compactMap { finding in
            guard finding.severity >= .advisory, let action = finding.remediation else { return nil }
            return seen.insert(action).inserted ? action : nil
        }
    }
}

nonisolated enum BanRiskEvaluator {
    /// Cloud/hosting providers frequently flagged by AI platforms when used as shared VPN exits.
    private static let highRiskCloudKeywords = [
        "amazon", "aws", "digitalocean", "hetzner", "ovh", "vultr", "linode", "akamai",
        "alibaba", "aliyun", "tencent", "oracle", "contabo", "choopa", "m247", "datacamp",
        "akile", "dmit", "misaka", "bage", "hytron", "bandwagon", "nube", "clawcloud"
    ]

    static func evaluate(
        outbound: OutboundIPReport?,
        recentCountries: [String],
        dualStack: DualStackReport?,
        services: [ServiceTarget: ServiceAvailabilityResult],
        overrides: ConfigurationOverrides,
        tunnel: TunnelRiskSnapshot,
        profile: ProfileRiskSnapshot?,
        localTimeZone: TimeZone = .current,
        preferredLanguage: String? = Locale.preferredLanguages.first
    ) -> BanRiskAssessment {
        var findings: [RiskFinding] = []
        var score = 0

        // 1. Outbound IP purity & region
        if let outbound {
            if let code = outbound.countryCode, ServiceTarget.aiRestrictedRegions.contains(code) {
                score += 45
                findings.append(RiskFinding(
                    id: "ip-region",
                    title: "出口地区不在 AI 服务支持列表",
                    detail: "当前出口位于 \(outbound.countryName)（\(code)），Claude / OpenAI 会直接拒绝或触发封控，请切换至美国、日本、新加坡或欧洲合规节点。",
                    severity: .critical,
                    remediation: nil
                ))
            }

            if outbound.isTor || outbound.isAbuser || (outbound.riskScore ?? 0) >= 60 {
                score += 40
                let scoreText = outbound.riskScore.map { "（风险分 \($0)/100）" } ?? ""
                findings.append(RiskFinding(
                    id: "ip-abuse",
                    title: "出口 IP 存在高危信誉标记",
                    detail: "当前 IP 命中 \(outbound.flags.isEmpty ? "高风险分" : outbound.flags.joined(separator: "、"))\(scoreText)，极易触发 Claude / ChatGPT 封号，建议更换更纯净的住宅或独享静态节点。",
                    severity: .critical,
                    remediation: nil
                ))
            } else if outbound.isVPN || outbound.isProxy || (outbound.riskScore ?? 0) > 20 {
                score += 22
                let scoreText = outbound.riskScore.map { "风险分 \($0)/100（高于安全阈值 20）" } ?? ""
                let flagText = outbound.flags.joined(separator: "、")
                let combined = [flagText, scoreText].filter { !$0.isEmpty }.joined(separator: "；")
                findings.append(RiskFinding(
                    id: "ip-proxy-flag",
                    title: "出口 IP 风险偏高或被识别为 VPN / 代理",
                    detail: "命中信号：\(combined)。日常使用容易弹 Cloudflare 验证或被限流。",
                    severity: .warning,
                    remediation: nil
                ))
            } else if outbound.kind == .hosting {
                let orgLower = outbound.organization?.lowercased() ?? ""
                let isKnownCloud = highRiskCloudKeywords.contains { orgLower.contains($0) }
                score += isKnownCloud ? 18 : 10
                findings.append(RiskFinding(
                    id: "ip-hosting",
                    title: isKnownCloud ? "出口属于常见云商机房段" : "出口为机房 IP",
                    detail: "组织：\(outbound.organization ?? "未知")。共享机房 IP 较住宅 IP 更容易被 AI 平台风控，建议为 AI 服务使用更纯净的家宽/ISP 节点。",
                    severity: isKnownCloud ? .warning : .advisory,
                    remediation: nil
                ))
            } else if outbound.kind == .residential || outbound.kind == .mobile || outbound.kind == .business {
                findings.append(RiskFinding(
                    id: "ip-clean",
                    title: "出口 IP 纯净度良好",
                    detail: "当前为\(outbound.kind.title)网络（\(outbound.countryName)），未命中滥用或代理黑名单。",
                    severity: .safe,
                    remediation: nil
                ))
            }

            // Subnet / ASN-level abuse contamination from ipapi.is
            if let abuseLevel = outbound.networkAbuseLevel, abuseLevel >= .elevated {
                let rawScore = outbound.companyAbuserScore ?? outbound.asnAbuserScore ?? abuseLevel.title
                switch abuseLevel {
                case .veryHigh:
                    score += 32
                    findings.append(RiskFinding(
                        id: "subnet-abuse",
                        title: "所属网段 / ASN 滥用污染极高",
                        detail: "网段污染指标：\(rawScore)。即使单个 IP 尚未被拉黑，所在机房/ASN 已有大量滥用 IP，极易触发 Claude 连坐风控。",
                        severity: .critical,
                        remediation: nil
                    ))
                case .high:
                    score += 18
                    findings.append(RiskFinding(
                        id: "subnet-abuse",
                        title: "所属网段 / ASN 滥用比例偏高",
                        detail: "网段污染指标：\(rawScore)。该网段存在较高比例的异常流量，建议使用更冷门或家宽 ISP 节点。",
                        severity: .warning,
                        remediation: nil
                    ))
                case .elevated:
                    score += 8
                    findings.append(RiskFinding(
                        id: "subnet-abuse",
                        title: "所属网段存在一定滥用记录",
                        detail: "网段污染指标：\(rawScore)。整体仍可使用，但高敏注册或付费操作建议优先选用极低污染节点。",
                        severity: .advisory,
                        remediation: nil
                    ))
                case .low, .veryLow:
                    break
                }
            }
        }

        // 2. Dual-stack IPv4/IPv6 consistency, AI multi-domain split exits, DNS resolver & STUN leak
        if let dualStack {
            if dualStack.hasAnthropicSplitExit {
                score += dualStack.hasAnthropicRegionSplit ? 38 : 28
                let summary = AIDomainEndpoint.allCases
                    .filter(\.isAnthropic)
                    .compactMap { endpoint -> String? in
                        guard let trace = dualStack.domainExits[endpoint] else { return nil }
                        let loc = trace.countryCode ?? "未知"
                        let proto = trace.isIPv6 ? "IPv6" : "IPv4"
                        return "\(endpoint.rawValue) → \(loc) \(proto)"
                    }
                    .joined(separator: "；")
                findings.append(RiskFinding(
                    id: "anthropic-split-exit",
                    title: "Claude / Anthropic 多域名走了不同出口",
                    detail: "\(summary)。claude.ai、api.anthropic.com 与 platform.claude.com 出口不一致（常见于机场对不同域名/IPv6做二次分流），极易触发封号。建议更换出口统一的节点，或在下方手动锁定单一静态节点。",
                    severity: .critical,
                    remediation: nil
                ))
            } else if let mainIP = outbound?.ip ?? dualStack.ipv4?.ip {
                let mismatched = AIDomainEndpoint.allCases.compactMap { endpoint -> String? in
                    guard let trace = dualStack.domainExits[endpoint], trace.ip != mainIP else { return nil }
                    return "\(endpoint.rawValue)（\(trace.countryCode ?? "未知")）"
                }
                if !mismatched.isEmpty {
                    score += 14
                    findings.append(RiskFinding(
                        id: "ai-main-exit-mismatch",
                        title: "AI 域名与主出口使用了不同 IP",
                        detail: "\(mismatched.joined(separator: "、")) 与主出口（\(mainIP)）不同。如果这是机场后台分流或独立锁定所致，请确认出口地区稳定且受支持。",
                        severity: .warning,
                        remediation: nil
                    ))
                }
            }

            if let stun = dualStack.domesticSTUN, let stunIP = stun.externalIP {
                let mainIP = outbound?.ip ?? dualStack.ipv4?.ip
                if let mainIP, stunIP != mainIP {
                    score += 32
                    findings.append(RiskFinding(
                        id: "stun-leak",
                        title: "STUN / WebRTC 暴露了另一公网 IP",
                        detail: "通过国内 STUN（\(stun.server)）检测到公网 IP \(stunIP)，与当前主出口（\(mainIP)）不同，浏览网页时可能通过 WebRTC 泄漏真实 IP。建议一键阻断 STUN。",
                        severity: .critical,
                        remediation: .blockSTUNLeak
                    ))
                }
            } else if !AntiBanTuning.isBlockingSTUN(in: overrides) {
                score += 5
                findings.append(RiskFinding(
                    id: "stun-unblocked",
                    title: "未阻断 STUN / WebRTC 端口",
                    detail: "建议开启「防 WebRTC / STUN 泄漏」，拦截 UDP 3478 / 19302 及国内 STUN 域名，防止直连暴露真实 IP。",
                    severity: .advisory,
                    remediation: .blockSTUNLeak
                ))
            }

            if let resolver = dualStack.dnsResolver,
               let exitCountry = outbound?.country, !exitCountry.isEmpty,
               !resolver.geo.isEmpty,
               !resolver.geo.localizedCaseInsensitiveContains(exitCountry) {
                score += 8
                findings.append(RiskFinding(
                    id: "dns-region-mismatch",
                    title: "DNS 解析器与出口地区不一致",
                    detail: "当前 DNS 解析器位于 \(resolver.geo)（\(resolver.ip)），而主出口为 \(outbound?.countryName ?? exitCountry)。属常见 Anycast 现象，但高敏场景建议尽量保持一致。",
                    severity: .advisory,
                    remediation: nil
                ))
            }

            // Detect shared Cloudflare WARP exits used by airports to unlock AI
            let warpTraces = ([dualStack.ipv4, dualStack.ipv6] + Array(dualStack.domainExits.values))
                .compactMap { $0 }
                .filter {
                    let value = $0.warp?.lowercased() ?? ""
                    return value == "on" || value == "plus"
                }
            if !warpTraces.isEmpty {
                score += 12
                findings.append(RiskFinding(
                    id: "warp-exit",
                    title: "出口经由 Cloudflare WARP 转发",
                    detail: "检测到当前节点底层套用了 Cloudflare WARP 共享出口。WARP IP 共享度较高，访问 Claude 时较容易频繁触发人机验证。",
                    severity: .warning,
                    remediation: nil
                ))
            }

            if dualStack.hasIPv6Leak {
                score += 35
                let v4Loc = dualStack.ipv4?.countryCode ?? "未知"
                let v6Loc = dualStack.ipv6?.countryCode ?? "未知"
                findings.append(RiskFinding(
                    id: "ipv6-leak",
                    title: "检测到 IPv6 地区泄漏",
                    detail: "IPv4 出口在 \(v4Loc)，但 IPv6 出口落在受限地区 \(v6Loc)。访问 Claude / OpenAI 时可能暴露真实归属地。",
                    severity: .critical,
                    remediation: .blockIPv6Leak
                ))
            } else if dualStack.hasRegionMismatch {
                score += 22
                let v4Loc = dualStack.ipv4?.countryCode ?? "未知"
                let v6Loc = dualStack.ipv6?.countryCode ?? "未知"
                findings.append(RiskFinding(
                    id: "ipv6-mismatch",
                    title: "IPv4 与 IPv6 出口地区不一致",
                    detail: "IPv4 位于 \(v4Loc)，IPv6 位于 \(v6Loc)。双栈地区分裂易被风控判定为异常代理，建议关闭 IPv6。",
                    severity: .warning,
                    remediation: .blockIPv6Leak
                ))
            } else if dualStack.ipv6 != nil && tunnel.ipv6Mode != "disabled" && overrides.dnsIPv6 != false {
                score += 6
                findings.append(RiskFinding(
                    id: "ipv6-active",
                    title: "IPv6 处于开启状态",
                    detail: "当前 IPv4 与 IPv6 地区一致，但为避免切换节点或网络波动时发生 IPv6 泄漏，建议按需开启「防 IPv6 泄漏」。",
                    severity: .advisory,
                    remediation: .blockIPv6Leak
                ))
            }
        } else if tunnel.ipv6Mode != "disabled" || overrides.dnsIPv6 != false {
            score += 5
            findings.append(RiskFinding(
                id: "ipv6-config",
                title: "未强制禁用 IPv6",
                detail: "可在下方一键启用「防 IPv6 泄漏」（禁用 TUN IPv6、仅 IPv4 查询并关闭 DNS IPv6）。",
                severity: .advisory,
                remediation: .blockIPv6Leak
            ))
        }

        // 3. AI service live probe results
        let aiResults = ServiceTarget.aiTargets.compactMap { services[$0] }
        let challengedAI = aiResults.filter { $0.status == .challenged }
        let restrictedAI = aiResults.filter { $0.status == .restricted }
        if !restrictedAI.isEmpty {
            score += 30
            let names = restrictedAI.map { $0.target.displayName }.joined(separator: "、")
            findings.append(RiskFinding(
                id: "ai-restricted",
                title: "部分 AI 服务明确提示受限",
                detail: "\(names) 返回地区受限或 403 拦截，当前出口不适合使用这些服务。",
                severity: .critical,
                remediation: .pinAINodes
            ))
        }
        if !challengedAI.isEmpty {
            score += 24
            let names = challengedAI.map { $0.target.displayName }.joined(separator: "、")
            findings.append(RiskFinding(
                id: "ai-challenged",
                title: "触发 Cloudflare / WAF 风控质询",
                detail: "\(names) 触发了人机验证或风控拦截，说明该出口 IP 信誉偏低，继续高频使用易被封号。",
                severity: .warning,
                remediation: .pinAINodes
            ))
        }

        // 4. Node stability & IP hopping
        if recentCountries.count >= 2 {
            findings.append(RiskFinding(
                id: "ip-hopping",
                title: "近期出口地区发生跳变",
                detail: "30 分钟内检测到多个出口地区（\(recentCountries.joined(separator: " → "))）。Claude 对短时间跨国切换 IP 较敏感，使用期间建议尽量保持同一地区节点；如需强固定可在下方手动设置独立节点。",
                severity: .advisory,
                remediation: nil
            ))
        }
        if let profile, profile.usesDynamicSwitching {
            score += 14
            let group = profile.activeGroupName ?? "当前策略组"
            findings.append(RiskFinding(
                id: "dynamic-group",
                title: "当前使用自动切换策略组",
                detail: "「\(group)」属于自动测速/负载均衡组，节点切换会导致 AI 会话出口 IP 频繁变化，建议为 AI 服务单独锁定静态节点。",
                severity: .warning,
                remediation: .pinAINodes
            ))
        }

        // 5. DNS leak hardening
        let dnsHardened = AntiBanTuning.hasSafeDNSHardening(in: overrides)
        if !dnsHardened {
            score += 10
            findings.append(RiskFinding(
                id: "dns-hardening",
                title: "未开启 DNS 遵从规则与 Fake-IP",
                detail: "开启 Fake-IP 与 dns.respect-rules 并使用加密 DoH 上游，可避免代理域名的 DNS 查询从本地直连泄漏。",
                severity: .advisory,
                remediation: .hardenDNS
            ))
        }

        // 6. Sniffer. QUIC support alone is not evidence of a leak.
        if overrides.sniffer != true {
            score += 6
            findings.append(RiskFinding(
                id: "sniffer",
                title: "未开启流量嗅探（Sniffer）",
                detail: "开启流量嗅探可防止客户端直连 IP 时绕过域名分流规则，保证 AI 流量全部走统一出口。",
                severity: .advisory,
                remediation: .enableSniffer
            ))
        }
        // 7. Timezone & language environment advisory (read-only)
        if let outbound, let exitTZName = outbound.timezone,
           let exitTZ = TimeZone(identifier: exitTZName) {
            let diffHours = abs(exitTZ.secondsFromGMT() - localTimeZone.secondsFromGMT()) / 3600
            if diffHours >= 6 {
                findings.append(RiskFinding(
                    id: "timezone-diff",
                    title: "系统时区与出口时区相差 \(diffHours) 小时",
                    detail: "本机为 \(localTimeZone.identifier)，出口为 \(exitTZName)。此项仅作提示（App 无法修改系统时区），网页端注册或高敏操作时请留意浏览器环境。",
                    severity: .advisory,
                    remediation: nil
                ))
            }
        }
        if let outbound,
           let code = outbound.countryCode,
           !["CN", "HK", "MO", "TW", "SG"].contains(code),
           let lang = preferredLanguage?.lowercased(),
           lang.hasPrefix("zh-hans") {
            findings.append(RiskFinding(
                id: "language-env",
                title: "系统首选语言与出口地区存在差异",
                detail: "本机首选语言为简体中文（\(preferredLanguage ?? "zh-Hans")），当前出口位于 \(outbound.countryName)（\(code)）。仅作参考提示，网页端高敏注册时可留意浏览器 Accept-Language 设置。",
                severity: .advisory,
                remediation: nil
            ))
        }

        let clampedScore = min(max(score, 0), 100)
        let hasCritical = findings.contains { $0.severity == .critical }
        let level: BanRiskAssessment.Level
        if hasCritical || clampedScore >= 55 {
            level = .high
        } else if clampedScore >= 25 || findings.contains(where: { $0.severity == .warning }) {
            level = .medium
        } else {
            level = .low
        }

        let sortedFindings = findings.sorted { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            return lhs.id < rhs.id
        }

        let actionableCount = sortedFindings.filter { $0.severity >= .advisory && $0.remediation != nil }.count
        let summary: String
        switch level {
        case .high:
            summary = actionableCount > 0
                ? "存在高封号风险项，建议更换合规纯净节点。下方有 \(actionableCount) 项可单独尝试的调优。"
                : "存在高封号风险项，建议立即切换至支持的纯净静态节点。"
        case .medium:
            summary = actionableCount > 0
                ? "存在中度风控隐患，下方有 \(actionableCount) 项可单独尝试的调优。"
                : "存在中度风控隐患，建议保持单一稳定出口并避免频繁切换地区。"
        case .low:
            summary = actionableCount > 0
                ? "当前出口与服务状态良好，另有 \(actionableCount) 项可选加固配置。"
                : "当前出口、双栈与防风控配置均处于良好状态。"
        }

        return BanRiskAssessment(
            level: level,
            score: clampedScore,
            summary: summary,
            findings: sortedFindings
        )
    }
}

@MainActor
@Observable
final class DualStackDetection {
    private(set) var report: DualStackReport?
    private(set) var isChecking = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        isChecking = false
        report = nil
    }

    func refresh() {
        task?.cancel()
        isChecking = true
        task = Task {
            let result = await DualStackProbe.check()
            guard !Task.isCancelled else { return }
            self.report = result
            self.isChecking = false
        }
    }
}

private nonisolated final class STUNProbeBridge: NSObject, ClashSTUNTestHandlerProtocol, @unchecked Sendable {
    private let server: String
    private let test: ClashSTUNTest
    private let lock = NSLock()
    private var continuation: CheckedContinuation<STUNLeakReport?, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(
        server: String,
        test: ClashSTUNTest,
        continuation: CheckedContinuation<STUNLeakReport?, Never>
    ) {
        self.server = server
        self.test = test
        self.continuation = continuation
    }

    func start() {
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self else { return }
            self.test.cancel()
            self.finish(STUNLeakReport(server: self.server, externalIP: nil, blocked: true))
        }
        test.start(server, handler: self)
    }

    func onProgress(_ progress: ClashSTUNTestProgress?) {}

    func onResult(_ result: ClashSTUNTestResult?) {
        let ip = result.flatMap { DualStackProbe.extractIP(fromExternalAddr: $0.externalAddr) }
        finish(STUNLeakReport(server: server, externalIP: ip, blocked: ip == nil))
    }

    func onError(_ message: String?) {
        finish(STUNLeakReport(server: server, externalIP: nil, blocked: true))
    }

    private func finish(_ report: STUNLeakReport?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let timer = timeoutTask
        timeoutTask = nil
        lock.unlock()
        timer?.cancel()
        cont?.resume(returning: report)
    }
}
