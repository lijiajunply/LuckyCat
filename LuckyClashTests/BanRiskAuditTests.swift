import Clash
import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

struct BanRiskAuditTests {
    @Test func parsesCloudflareDualStackTrace() {
        let trace = """
        fl=123f45
        h=1.1.1.1
        ip=203.0.113.10
        loc=US
        tls=TLSv1.3
        warp=off
        """
        let parsed = DualStackProbe.parseTrace(trace)
        #expect(parsed?.ip == "203.0.113.10")
        #expect(parsed?.countryCode == "US")
        #expect(parsed?.warp == "off")
        #expect(parsed?.tls == "TLSv1.3")
    }

    @Test func detectsIPv6LeakAndMismatch() {
        let leak = DualStackReport(
            ipv4: .init(ip: "1.2.3.4", countryCode: "US", warp: "off", tls: "TLSv1.3"),
            ipv6: .init(ip: "240e::1", countryCode: "CN", warp: "off", tls: "TLSv1.3"),
            checkedAt: .now
        )
        #expect(leak.hasIPv6Leak)
        #expect(leak.hasRegionMismatch)

        let clean = DualStackReport(
            ipv4: .init(ip: "1.2.3.4", countryCode: "JP", warp: "off", tls: "TLSv1.3"),
            ipv6: nil,
            checkedAt: .now
        )
        #expect(!clean.hasIPv6Leak)
        #expect(!clean.hasRegionMismatch)
    }

    @Test func evaluatorFlagsHighRiskRestrictedAndLeakingSetup() {
        let outbound = OutboundIPReport(
            ip: "198.51.100.8",
            countryCode: "HK",
            country: "Hong Kong",
            kind: .hosting,
            organization: "DigitalOcean LLC",
            asn: 14061,
            isProxy: true,
            isVPN: true,
            isTor: false,
            isAbuser: true,
            riskScore: 88,
            timezone: "Asia/Hong_Kong",
            hasSecurityMetadata: true,
            source: "ipquery.io",
            checkedAt: .now
        )
        let dualStack = DualStackReport(
            ipv4: .init(ip: "198.51.100.8", countryCode: "US", warp: "off", tls: "TLSv1.3"),
            ipv6: .init(ip: "240e::1", countryCode: "CN", warp: "off", tls: "TLSv1.3"),
            checkedAt: .now
        )
        let services: [ServiceTarget: ServiceAvailabilityResult] = [
            .claude: .init(target: .claude, status: .challenged, latency: 120, region: "US", detail: "CF challenge"),
            .claudeAPI: .init(target: .claudeAPI, status: .restricted, latency: 90, region: nil, detail: "403"),
        ]
        let assessment = BanRiskEvaluator.evaluate(
            outbound: outbound,
            recentCountries: ["US", "JP"],
            dualStack: dualStack,
            services: services,
            overrides: .empty,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "config", queryMode: "config", bypassPrivate: false),
            profile: ProfileRiskSnapshot(
                trafficMode: .rule,
                activeGroupName: "Auto",
                activeGroupType: "url-test",
                hasFixedMember: false
            ),
            localTimeZone: TimeZone(identifier: "Asia/Shanghai")!
        )

        #expect(assessment.level == .high)
        #expect(assessment.score >= 80)
        #expect(assessment.findings.contains { $0.id == "ip-region" && $0.severity == .critical })
        #expect(assessment.findings.contains { $0.id == "ipv6-leak" && $0.remediation == .blockIPv6Leak })
        #expect(assessment.findings.contains { $0.id == "ip-hopping" && $0.severity == .advisory && $0.remediation == nil })
        #expect(assessment.findings.contains { $0.id == "dynamic-group" })
        #expect(assessment.actionableRemediations.contains(.blockIPv6Leak))
        #expect(assessment.actionableRemediations.contains(.hardenDNS))
        #expect(!assessment.findings.contains { $0.id == "quic" })
    }

    @Test func evaluatorReportsLowRiskWhenHardenedAndResidential() {
        let outbound = OutboundIPReport(
            ip: "73.12.34.56",
            countryCode: "US",
            country: "United States",
            kind: .residential,
            organization: "Comcast Cable",
            asn: 7922,
            riskScore: 4,
            timezone: "America/Los_Angeles",
            hasSecurityMetadata: true,
            source: "ipquery.io",
            checkedAt: .now
        )
        let state = AntiBanTuningState(
            blockIPv6Leak: true,
            hardenDNS: true,
            dnsPreset: .cloudflareDoH,
            enableSniffer: true,
            blockQUIC: true,
            blockSTUNLeak: true,
            pinnedNodes: [.claude: "US-Static-01"]
        )
        let overrides = AntiBanTuning.apply(state, to: .empty)
        let assessment = BanRiskEvaluator.evaluate(
            outbound: outbound,
            recentCountries: ["US"],
            dualStack: DualStackReport(
                ipv4: .init(ip: "73.12.34.56", countryCode: "US", warp: "off", tls: "TLSv1.3"),
                ipv6: nil,
                domainExits: [
                    .claudeWeb: .init(ip: "73.12.34.56", countryCode: "US", warp: "off", tls: "TLSv1.3"),
                    .anthropicAPI: .init(ip: "73.12.34.56", countryCode: "US", warp: "off", tls: "TLSv1.3"),
                ],
                dnsResolver: .init(ip: "1.1.1.1", geo: "United States - Cloudflare"),
                domesticSTUN: .init(server: "stun.miwifi.com:3478", externalIP: nil, blocked: true),
                checkedAt: .now
            ),
            services: [
                .claude: .init(target: .claude, status: .reachable, latency: 85, region: "US"),
                .claudeAPI: .init(target: .claudeAPI, status: .reachable, latency: 72, region: nil),
            ],
            overrides: overrides,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "disabled", queryMode: "ipv4-only", bypassPrivate: false),
            profile: ProfileRiskSnapshot(
                trafficMode: .rule,
                activeGroupName: "Proxy",
                activeGroupType: "select",
                hasFixedMember: true
            ),
            localTimeZone: TimeZone(identifier: "America/Los_Angeles")!,
            preferredLanguage: "en-US"
        )

        #expect(assessment.level == .low)
        #expect(assessment.score == 0)
        #expect(assessment.actionableRemediations.isEmpty)
    }

    @Test func antiBanTuningPreservesUserAuthoredPrependRules() {
        var base = ConfigurationOverrides.empty
        base.prependRules = [
            "DOMAIN-SUFFIX,mycompany.internal,DIRECT",
            "IP-CIDR,10.0.0.0/8,DIRECT"
        ]

        let state = AntiBanTuningState(
            blockIPv6Leak: true,
            hardenDNS: true,
            dnsPreset: .cloudflareDoH,
            enableSniffer: true,
            blockQUIC: true,
            blockSTUNLeak: true,
            pinnedNodes: [.claude: "US-Res-1", .chatGPT: "JP-Res-2"]
        )
        let applied = AntiBanTuning.apply(state, to: base)

        #expect(applied.dnsIPv6 == false)
        #expect(applied.dnsMode == .fakeIP)
        #expect(applied.dnsRespectRules == true)
        #expect(applied.nameservers == nil)
        #expect(applied.proxyServerNameservers == AntiBanTuning.directProxyServerNameservers)
        #expect(applied.fallback == AntiBanDNSPreset.cloudflareDoH.nameservers)
        #expect(applied.sniffer == true)
        #expect(AntiBanTuning.isBlockingQUIC(in: applied))
        #expect(applied.prependRules.contains("DOMAIN-SUFFIX,claude.ai,US-Res-1"))
        #expect(applied.prependRules.contains("DOMAIN-SUFFIX,openai.com,JP-Res-2"))
        #expect(applied.prependRules.contains("DOMAIN-SUFFIX,mycompany.internal,DIRECT"))
        #expect(applied.prependRules.contains("IP-CIDR,10.0.0.0/8,DIRECT"))

        // Round-trip reading should match the applied state.
        let readBack = AntiBanTuning.readState(
            overrides: applied,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "disabled", queryMode: "ipv4-only", bypassPrivate: false)
        )
        #expect(readBack == state)

        // Clearing tuning keeps user-authored rules intact and clears managed DNS fields.
        let cleared = AntiBanTuning.apply(
            AntiBanTuningState(
                blockIPv6Leak: false,
                hardenDNS: false,
                dnsPreset: .keepConfig,
                enableSniffer: false,
                blockQUIC: false,
                blockSTUNLeak: false,
                pinnedNodes: [:]
            ),
            to: applied
        )
        #expect(!AntiBanTuning.isBlockingQUIC(in: cleared))
        #expect(!AntiBanTuning.isBlockingSTUN(in: cleared))
        #expect(!cleared.prependRules.contains { $0.contains("claude.ai") })
        #expect(cleared.proxyServerNameservers == nil)
        #expect(cleared.fallback == nil)
        #expect(cleared.prependRules == base.prependRules)
    }

    @Test func compatibilityPreservesPartialRulesAndIndependentSettings() throws {
        var custom = ConfigurationOverrides.empty
        custom.prependRules = [
            "DOMAIN-SUFFIX,openai.com,DIRECT",
            "DOMAIN-SUFFIX,chatgpt.com,Proxy",
            AntiBanTuning.stunRejectRules[0]
        ]
        custom.dnsMode = .fakeIP
        custom.dnsRespectRules = true
        custom.proxyServerNameservers = ["192.168.1.1"]
        let suite = "BanRiskAuditTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ipv4-only", forKey: TunnelNetworkOptions.queryMode)
        var tuned = custom
        tuned.prependRules.insert(AntiBanTuning.quicRejectRule, at: 0)
        let current = AntiBanTuning.readState(overrides: tuned, tunnel: .current(defaults: defaults))
        #expect(current.pinnedNodes.isEmpty)
        #expect(!AntiBanTuning.hasAIPinningRules(in: custom))
        #expect(AntiBanTuning.stripAIPinningRules(from: custom) == custom)
        let restored = AntiBanTuning.compatible(from: current)
        #expect(AntiBanTuning.apply(restored, to: tuned) == custom)
        #expect(!AntiBanTuning.applyTunnelOptions(restored, defaults: defaults))
        #expect(defaults.string(forKey: TunnelNetworkOptions.queryMode) == "ipv4-only")
    }

    @Test func compatibilityTuningRestoresLegacyProfileAndTunnelSettings() throws {
        let baseYAML = """
        mode: rule
        proxies:
          - name: US-Static-01
            type: ss
            server: us.example.com
            port: 8388
            cipher: aes-128-gcm
            password: secret
        proxy-groups:
          - name: Proxy
            type: select
            proxies:
              - US-Static-01
        rules:
          - MATCH,Proxy
        """
        // Simulate a user who previously had foreign DoH written into `nameservers`.
        var legacyBroken = ConfigurationOverrides.empty
        legacyBroken.dnsMode = .fakeIP
        legacyBroken.dnsRespectRules = true

        let legacy = AntiBanTuningState(
            blockIPv6Leak: true,
            hardenDNS: true,
            dnsPreset: .cloudflareDoH,
            enableSniffer: true,
            blockQUIC: true,
            blockSTUNLeak: true,
            pinnedNodes: [.chatGPT: "US-Static-01"]
        )
        let customRule = "DOMAIN-SUFFIX,example.org,DIRECT"
        legacyBroken.prependRules = [customRule]
        var tuned = AntiBanTuning.apply(legacy, to: legacyBroken)
        tuned.nameservers = AntiBanDNSPreset.cloudflareDoH.nameservers
        let recommended = AntiBanTuning.compatible(from: legacy)
        let applied = AntiBanTuning.apply(recommended, to: tuned)
        #expect(applied.nameservers == nil)
        #expect(applied.proxyServerNameservers == nil)
        #expect(applied.fallback == nil)
        #expect(applied.dnsMode == nil)
        #expect(applied.dnsRespectRules == nil)
        #expect(applied.dnsIPv6 == nil)
        #expect(applied.sniffer == nil)
        #expect(applied.prependRules.contains(customRule))

        let suite = "BanRiskAuditTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AntiBanTuning.applyTunnelOptions(legacy, defaults: defaults))
        #expect(AntiBanTuning.applyTunnelOptions(recommended, defaults: defaults))
        #expect(defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) == "config")
        #expect(defaults.string(forKey: TunnelNetworkOptions.queryMode) == "config")

        let composed = try ClashOverridePipeline.compose(baseYAML, global: applied, profile: .empty)
        var validationError: NSError?
        let valid = ClashValidateConfigShape(composed, &validationError)
        #expect(valid, "Clash rejected composed YAML: \(validationError?.localizedDescription ?? "unknown")")
        #expect(composed.contains("DOMAIN-SUFFIX,openai.com,US-Static-01"))
        #expect(!composed.contains("AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"))
        #expect(!composed.contains("AND,((NETWORK,UDP),(DST-PORT,3478)),REJECT"))
        #expect(!composed.contains("DOMAIN-KEYWORD,stun,REJECT"))
    }

    @Test func detectsAnthropicSplitExitsSTUNLeakAndAkileHosting() throws {
        // Akile LLC reported by ipquery with is_datacenter=false must still be classified as hosting.
        let akileReport = try OutboundIPSources.parseIpQuery(Data("""
        {"ip":"103.156.242.195","isp":{"asn":"AS61112","org":"Akile LLC"},\
        "location":{"country":"Taiwan","country_code":"TW"},\
        "risk":{"is_mobile":false,"is_vpn":false,"is_tor":false,"is_proxy":false,"is_datacenter":false}}
        """.utf8))
        #expect(akileReport.kind == .hosting)

        // ipapi.is nested company & asn objects
        let ipApiReport = try OutboundIPSources.parseIpApiIs(Data("""
        {"ip":"103.156.242.195","is_datacenter":true,"is_proxy":false,\
        "company":{"name":"Akile LLC","type":"hosting"},\
        "asn":{"asn":61112,"org":"Akile LLC","type":"hosting"},\
        "location":{"country":"Taiwan","country_code":"TW","timezone":"Asia/Taipei"}}
        """.utf8))
        #expect(ipApiReport.kind == .hosting)
        #expect(ipApiReport.organization == "Akile LLC")
        #expect(ipApiReport.asn == 61_112)
        #expect(ipApiReport.countryCode == "TW")

        // Anthropic split exit + domestic STUN leak + DNS region mismatch
        let ds = DualStackReport(
            ipv4: .init(ip: "103.156.242.195", countryCode: "TW", warp: "off", tls: "TLSv1.3"),
            ipv6: nil,
            domainExits: [
                .claudeWeb: .init(ip: "185.220.236.140", countryCode: "TW", warp: "off", tls: "TLSv1.3"),
                .anthropicAPI: .init(ip: "2401:7a40:1079:f02c::1", countryCode: "JP", warp: "off", tls: "TLSv1.3"),
                .claudePlatform: .init(ip: "2401:7a40:1079:f02c::2", countryCode: "JP", warp: "off", tls: "TLSv1.3"),
            ],
            dnsResolver: .init(ip: "162.159.97.124", geo: "Hong Kong - Cloudflare, Inc."),
            domesticSTUN: .init(server: "stun.miwifi.com:3478", externalIP: "117.82.7.88", blocked: false),
            checkedAt: .now
        )
        #expect(ds.hasAnthropicSplitExit)
        #expect(ds.hasAnthropicRegionSplit)

        let assessment = BanRiskEvaluator.evaluate(
            outbound: akileReport,
            recentCountries: ["TW"],
            dualStack: ds,
            services: [:],
            overrides: .empty,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "disabled", queryMode: "ipv4-only", bypassPrivate: false),
            profile: nil
        )
        #expect(assessment.level == .high)
        #expect(assessment.findings.contains { $0.id == "anthropic-split-exit" && $0.severity == .critical })
        #expect(assessment.findings.contains { $0.id == "stun-leak" && $0.remediation == .blockSTUNLeak })
        #expect(assessment.findings.contains { $0.id == "dns-region-mismatch" })
    }

    @Test func detectsSubnetAbuseScoreWarpExitAndTightRiskScoreThreshold() throws {
        let dirtySubnet = try OutboundIPSources.parseIpApiIs(Data("""
        {"ip":"5.181.168.10","is_datacenter":true,"is_proxy":false,\
        "company":{"name":"Example Hosting LLC","type":"hosting","abuser_score":"0.4883 (Very High)"},\
        "asn":{"asn":99999,"org":"Example Hosting LLC","type":"hosting","abuser_score":"0.05 (High)"},\
        "location":{"country":"United States","country_code":"US","timezone":"America/New_York"}}
        """.utf8))
        #expect(dirtySubnet.networkAbuseLevel == .veryHigh)
        #expect(dirtySubnet.quality == .risky)

        let ds = DualStackReport(
            ipv4: .init(ip: "5.181.168.10", countryCode: "US", warp: "on", tls: "TLSv1.3"),
            ipv6: nil,
            checkedAt: .now
        )
        let assessment = BanRiskEvaluator.evaluate(
            outbound: dirtySubnet,
            recentCountries: ["US"],
            dualStack: ds,
            services: [:],
            overrides: .empty,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "disabled", queryMode: "ipv4-only", bypassPrivate: false),
            profile: nil,
            localTimeZone: TimeZone(identifier: "America/New_York")!,
            preferredLanguage: "zh-Hans-CN"
        )
        #expect(assessment.level == .high)
        #expect(assessment.findings.contains { $0.id == "subnet-abuse" && $0.severity == .critical })
        #expect(assessment.findings.contains { $0.id == "warp-exit" && $0.severity == .warning })
        #expect(assessment.findings.contains { $0.id == "language-env" && $0.severity == .advisory })

        // Risk score > 20 triggers warning (aligned with Scamalytics threshold).
        let mediumScoreIP = OutboundIPReport(
            ip: "73.12.34.57",
            countryCode: "US",
            country: "United States",
            kind: .residential,
            organization: "Comcast Cable",
            asn: 7922,
            riskScore: 28,
            source: "ipquery.io",
            checkedAt: .now
        )
        let scoreAssessment = BanRiskEvaluator.evaluate(
            outbound: mediumScoreIP,
            recentCountries: ["US"],
            dualStack: nil,
            services: [:],
            overrides: .empty,
            tunnel: TunnelRiskSnapshot(ipv6Mode: "disabled", queryMode: "ipv4-only", bypassPrivate: false),
            profile: nil,
            localTimeZone: TimeZone(identifier: "America/New_York")!,
            preferredLanguage: "en-US"
        )
        #expect(scoreAssessment.findings.contains { $0.id == "ip-proxy-flag" && $0.severity == .warning })
    }

    @Test func filtersSubscriptionInfoNodesAndStripsGlobalPinning() {
        #expect(AntiBanTuning.isInformationalNodeName("剩余流量：81.33 GB"))
        #expect(AntiBanTuning.isInformationalNodeName("套餐到期：2026-12-31"))
        #expect(AntiBanTuning.isInformationalNodeName("官网：example.com"))
        #expect(!AntiBanTuning.isInformationalNodeName("美国 A1-小火箭"))
        #expect(!AntiBanTuning.isInformationalNodeName("台湾 05"))

        var global = ConfigurationOverrides.empty
        global.prependRules = [
            "DOMAIN-SUFFIX,claude.ai,剩余流量：81.33 GB",
            "DOMAIN-SUFFIX,openai.com,剩余流量：81.33 GB",
            "DOMAIN-SUFFIX,mycompany.internal,DIRECT"
        ]
        #expect(AntiBanTuning.hasAIPinningRules(in: global))
        let stripped = AntiBanTuning.stripAIPinningRules(from: global)
        #expect(!AntiBanTuning.hasAIPinningRules(in: stripped))
        #expect(stripped.prependRules == ["DOMAIN-SUFFIX,mycompany.internal,DIRECT"])
    }
}
