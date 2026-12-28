import Foundation
import NetworkExtension
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

@MainActor
private final class TrialVPN: TuningConnection {
    var library: ProfileLibrary
    var status: NEVPNStatus = .connected
    var isActive: Bool { status == .connected }
    var routeChangesInFlight = 0
    var saved: [ConfigurationOverrides] = []
    var connects = 0
    var failFirstConnection = false

    init() {
        let node = Profile.Node(id: UUID(), name: "Static", endpoint: "example.com")
        let profile = Profile(id: UUID(), name: "Test", nodes: [node], selectedNodeID: node.id,
                              engine: .clash, overrides: ConfigurationOverrides(prependRules: ["DOMAIN,example.org,DIRECT"]))
        library = ProfileLibrary(profiles: [profile], selectedProfileID: profile.id)
    }

    func isRunningProfile(_ id: UUID) -> Bool { isActive && id == library.selectedProfileID }
    func canUpdateProfile(_ id: UUID) -> Bool { true }
    func updateStatus() async {}
    func disconnectForTermination(timeout: Duration) async throws { status = .disconnected }
    func connect() async {
        connects += 1
        status = failFirstConnection && connects == 1 ? .disconnected : .connected
    }
    func saveOverrides(_ overrides: ConfigurationOverrides, profileID: UUID?) async throws {
        #expect(profileID == library.profiles[0].id)
        saved.append(overrides)
        library.profiles[0].overrides = overrides
    }
}

@MainActor
struct TuningModeTests {
    @Test func modesPreserveExistingPinsAndApplyIndividualProtections() {
        var current = AntiBanTuning.readState(overrides: .empty, tunnel: .init(ipv6Mode: "config", queryMode: "config", bypassPrivate: false))
        current.pinnedNodes[.chatGPT] = "Existing"
        let balanced = TuningMode.defaultMode.settings(from: current, ipv6Leak: false)
        #expect(TuningMode.defaultMode == .balanced)
        #expect(balanced.hardenDNS && balanced.blockSTUNLeak)
        #expect(!balanced.enableSniffer && !balanced.blockIPv6Leak && !balanced.blockQUIC)
        #expect(balanced.pinnedNodes == current.pinnedNodes)
        #expect(TuningMode.balanced.settings(from: current, ipv6Leak: true).blockIPv6Leak)
        let strict = TuningMode.strict.settings(from: current, ipv6Leak: false)
        #expect(strict.pinnedNodes == current.pinnedNodes)
        #expect(strict.enableSniffer && strict.blockQUIC && strict.blockIPv6Leak)
        #expect(strict.blockSTUNLeak && strict.hardenDNS)
        #expect(TuningMode.compatible.settings(from: strict, ipv6Leak: true) == current)
    }

    private func automaticProfile() -> Profile {
        let japan = Profile.Node(id: UUID(), name: "日本 1", endpoint: "jp.example.com")
        let singapore = Profile.Node(id: UUID(), name: "新加坡 1", endpoint: "sg.example.com")
        let group = ClashImportGroup(name: "自动测速", type: "url-test", members: [japan.name, singapore.name])
        return Profile(id: UUID(), name: "Test", nodes: [japan, singapore], selectedNodeID: japan.id,
                       engine: .clash, clashGroup: "代理", clashGroups: [group], clashSelectedMember: group.name)
    }

    @Test(arguments: [TuningMode.balanced, .strict])
    func automaticGroupNeverPinsLastOrFirstNode(_ mode: TuningMode) async throws {
        let suite = "TuningTrial.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vpn = TrialVPN()
        let profile = automaticProfile()
        vpn.library = ProfileLibrary(profiles: [profile], selectedProfileID: profile.id)
        let trial = TuningTrial()
        await trial.apply(mode, vpn: vpn, defaults: defaults, probe: { _ in [.claude: .accessible] }, detectLeak: { false })
        #expect(trial.failure == nil)
        let saved = try #require(vpn.saved.first)
        #expect(!AntiBanTuning.hasAIPinningRules(in: saved))
        #expect(!saved.prependRules.contains { $0.contains("日本") })
    }

    @Test func chatGPTSetupRequiresExplicitValidNodeAndPreservesOtherPins() throws {
        let profile = automaticProfile()
        let tunnel = TunnelRiskSnapshot(ipv6Mode: "config", queryMode: "config", bypassPrivate: false)
        var current = AntiBanTuning.readState(overrides: .empty, tunnel: tunnel)
        current.pinnedNodes[.claude] = "日本 1"
        for invalid in ["", "自动测速", "已删除"] {
            #expect(AntiBanTuning.chatGPTPreset(from: current, node: invalid, profile: profile) == nil)
        }
        let next = try #require(AntiBanTuning.chatGPTPreset(from: current, node: "新加坡 1", profile: profile))
        #expect(next.hardenDNS && next.blockIPv6Leak && next.enableSniffer && next.blockQUIC)
        #expect(next.pinnedNodes == [.claude: "日本 1", .chatGPT: "新加坡 1"])
        let saved = AntiBanTuning.apply(next, to: .empty)
        var cleared = next
        cleared.pinnedNodes.removeAll()
        let restored = AntiBanTuning.apply(cleared, to: saved)
        #expect(!AntiBanTuning.hasAIPinningRules(in: restored))
        #expect(AntiBanTuning.isBlockingQUIC(in: restored))
        #expect(AntiBanTuning.hasSafeDNSHardening(in: restored))
    }

    @Test func repeatedFailureRestoresProfileAndExactTunnelDefaults() async throws {
        let suite = "TuningTrial.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("enabled", forKey: TunnelNetworkOptions.ipv6Mode)
        let original = TuningTunnelSettings(defaults: defaults)
        let vpn = TrialVPN()
        let profile = vpn.library.selectedProfile
        let trial = TuningTrial()
        var requests: [Set<TuningEndpoint>] = []
        await trial.apply(.strict, vpn: vpn, defaults: defaults, probe: { targets in
            requests.append(targets)
            if requests.count == 1 { return [.codex: .accessible, .t3: .responding, .google: .offline] }
            return [.codex: .offline, .t3: .responding]
        })
        #expect(requests == [Set(TuningEndpoint.allCases), [.codex, .t3], [.codex]])
        #expect(vpn.saved.count == 2)
        #expect(vpn.library.selectedProfile?.overrides == profile?.overrides)
        #expect(TuningTunnelSettings(defaults: defaults) == original)
        #expect(vpn.connects == 2)
        #expect(trial.failure?.contains("Codex") == true)
        #expect(!trial.running)
    }

    @Test func temporaryFailureKeepsBalancedMode() async throws {
        let suite = "TuningTrial.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vpn = TrialVPN()
        let trial = TuningTrial()
        var count = 0
        await trial.apply(.balanced, vpn: vpn, defaults: defaults, probe: { _ in
            count += 1
            return [.t3: count == 2 ? .offline : .accessible]
        }, detectLeak: { false })
        #expect(count == 3)
        #expect(trial.failure == nil)
        #expect(vpn.saved.count == 1)
        #expect(vpn.connects == 0)
        let saved = try #require(vpn.saved.first)
        #expect(AntiBanTuning.isBlockingSTUN(in: saved))
        #expect(!AntiBanTuning.isBlockingQUIC(in: saved))
    }

    @Test func failedReconnectRollsBackBeforeRetryingConnection() async throws {
        let suite = "TuningTrial.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vpn = TrialVPN()
        vpn.failFirstConnection = true
        let original = vpn.library.selectedProfile?.overrides
        let trial = TuningTrial()
        await trial.apply(.balanced, vpn: vpn, defaults: defaults, probe: { _ in [.openAI: .accessible] }, detectLeak: { true })
        #expect(vpn.library.selectedProfile?.overrides == original)
        #expect(vpn.connects == 2 && vpn.isActive)
        #expect(defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) == nil)
        #expect(trial.failure?.contains("已恢复") == true)
    }

    @Test func balancedRechecksIPv6AfterLeavingStrictMode() async throws {
        let suite = "TuningTrial.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("disabled", forKey: TunnelNetworkOptions.ipv6Mode)
        defaults.set("ipv4-only", forKey: TunnelNetworkOptions.queryMode)
        let vpn = TrialVPN()
        vpn.library.profiles[0].overrides?.dnsIPv6 = false
        let trial = TuningTrial()
        await trial.apply(.balanced, vpn: vpn, defaults: defaults, probe: { _ in [.t3: .accessible] }, detectLeak: {
            #expect(vpn.connects == 1)
            #expect(defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) == "config")
            return true
        })
        #expect(trial.failure == nil)
        #expect(vpn.connects == 2)
        #expect(vpn.library.selectedProfile?.overrides?.dnsIPv6 == false)
        #expect(defaults.string(forKey: TunnelNetworkOptions.ipv6Mode) == "disabled")
    }

    @Test func missingBaselineDoesNotWriteAnything() async {
        let vpn = TrialVPN()
        let trial = TuningTrial()
        await trial.apply(.strict, vpn: vpn, probe: { _ in [.codex: .offline] })
        #expect(vpn.saved.isEmpty && vpn.connects == 0)
        #expect(trial.failure != nil)
    }

    @Test func detectsNewHTTPDenialButAcceptsAPIAuthentication() {
        #expect(TuningEndpoint.Access(http: 401) == .accessible)
        #expect(TuningEndpoint.regressions(from: [.codex: .accessible, .t3: .responding],
                                           to: [.codex: .init(http: 403), .t3: .init(http: 403)]) == [.codex])
    }
}
