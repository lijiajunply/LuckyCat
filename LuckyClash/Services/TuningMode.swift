import Foundation
import NetworkExtension
import Observation

nonisolated enum TuningMode: String, CaseIterable, Identifiable {
    case compatible = "兼容"
    case balanced = "均衡"
    case strict = "严格"

    static let defaultMode: Self = .balanced
    var id: Self { self }

    var detail: String {
        switch self {
        case .compatible: "恢复配置原有的 DNS 和网络协议设置，保留 AI 节点锁定。"
        case .balanced: "加固 DNS、阻断 STUN，检测到 IPv6 出口泄漏时限制 IPv6。保留手动嗅探设置，允许 QUIC。"
        case .strict: "启用全部防护，强制 IPv4 并阻断 QUIC。部分 App、语音或视频通话可能无法连接。"
        }
    }

    func settings(from current: AntiBanTuningState, node: String?, ipv6Leak: Bool) -> AntiBanTuningState {
        var next = AntiBanTuning.compatible(from: current)
        guard self != .compatible else { return next }
        next.blockIPv6Leak = self == .strict || ipv6Leak
        next.hardenDNS = true
        next.dnsPreset = current.dnsPreset == .keepConfig ? .cloudflareDoH : current.dnsPreset
        next.enableSniffer = self == .strict || current.enableSniffer
        next.blockQUIC = self == .strict
        next.blockSTUNLeak = true
        if let node, !node.isEmpty {
            for group in AIServiceGroup.allCases where next.pinnedNodes[group]?.isEmpty != false {
                next.pinnedNodes[group] = node
            }
        }
        return next
    }
}

nonisolated enum TuningEndpoint: String, CaseIterable, Sendable {
    case t3 = "T3 Code"
    case codex = "Codex"
    case openAI = "OpenAI API"
    case claude = "Claude"
    case google = "Google"
    case gemini = "Gemini"
    case cursor = "Cursor"

    var url: URL {
        switch self {
        case .t3: URL(string: "https://t3.codes/")!
        case .codex: URL(string: "https://chatgpt.com/codex")!
        case .openAI: ServiceTarget.openAIAPI.url
        case .claude: ServiceTarget.claude.url
        case .google: ServiceTarget.google.url
        case .gemini: ServiceTarget.gemini.url
        case .cursor: ServiceTarget.cursor.url
        }
    }

    // A 403 still proves HTTPS connectivity. Detect both a new access denial
    // and loss of transport to an endpoint that was already challenging us.
    enum Access: Int, Sendable {
        case offline, responding, accessible

        init(http: Int) {
            self = (200..<400).contains(http) || http == 401 ? .accessible : .responding
        }
    }

    typealias Report = [Self: Access]

    static func probe(_ endpoints: Set<Self>) async -> Report {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 9
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: (Self, Access).self) { group in
            for endpoint in endpoints {
                group.addTask {
                    do {
                        let (_, response) = try await session.bytes(from: endpoint.url)
                        guard let http = response as? HTTPURLResponse else { return (endpoint, .offline) }
                        return (endpoint, Access(http: http.statusCode))
                    } catch {
                        return (endpoint, .offline)
                    }
                }
            }
            var results: Report = [:]
            for await (target, access) in group { results[target] = access }
            return results
        }
    }

    static func regressions(from baseline: Report, to result: Report) -> Set<Self> {
        Set(baseline.compactMap { endpoint, access in
            (result[endpoint] ?? .offline).rawValue < access.rawValue ? endpoint : nil
        })
    }
}

nonisolated struct TuningTunnelSettings: Equatable {
    let ipv6: String?
    let query: String?

    init(defaults: UserDefaults = .standard) {
        ipv6 = defaults.string(forKey: TunnelNetworkOptions.ipv6Mode)
        query = defaults.string(forKey: TunnelNetworkOptions.queryMode)
    }

    func restore(defaults: UserDefaults = .standard) {
        defaults.set(ipv6, forKey: TunnelNetworkOptions.ipv6Mode)
        defaults.set(query, forKey: TunnelNetworkOptions.queryMode)
    }
}

@MainActor protocol TuningConnection: AnyObject {
    var library: ProfileLibrary { get }
    var status: NEVPNStatus { get }
    var isActive: Bool { get }
    var routeChangesInFlight: Int { get }
    func isRunningProfile(_ id: UUID) -> Bool
    func canUpdateProfile(_ id: UUID) -> Bool
    func updateStatus() async
    func disconnectForTermination(timeout: Duration) async throws
    func connect() async
    func saveOverrides(_ overrides: ConfigurationOverrides, profileID: UUID?) async throws
}

extension PrototypeVPN: TuningConnection {}

@MainActor @Observable
final class TuningTrial {
    private(set) var running = false
    private(set) var progress: String?
    private(set) var failure: String?
    private(set) var profileID: UUID?

    func clearResult() {
        guard !running else { return }
        progress = nil
        failure = nil
    }

    // Never compare a direct connection against the candidate VPN.
    private func requireConnection(_ vpn: any TuningConnection, id: UUID) throws {
        guard vpn.library.selectedProfileID == id, vpn.isRunningProfile(id),
              vpn.status == .connected, vpn.canUpdateProfile(id), vpn.routeChangesInFlight == 0 else {
            throw ClashLiveFailure.rejected("当前配置的 VPN 连接已变化。")
        }
    }

    private func waitForConnection(_ vpn: any TuningConnection, id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while vpn.isActive && vpn.status != .connected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            await vpn.updateStatus()
        }
        try requireConnection(vpn, id: id)
    }

    static func reconnect(_ vpn: any TuningConnection, id: UUID) async throws {
        guard vpn.library.selectedProfileID == id, !vpn.isActive || vpn.isRunningProfile(id) else {
            throw ClashLiveFailure.rejected("配置已切换，未重连。")
        }
        if vpn.isActive { try await vpn.disconnectForTermination(timeout: .seconds(15)) }
        guard vpn.library.selectedProfileID == id else { throw PrototypeError.missingConfiguration }
        await vpn.connect()
    }

    static func verify(
        baseline: TuningEndpoint.Report,
        probe: (Set<TuningEndpoint>) async throws -> TuningEndpoint.Report
    ) async throws {
        let targets = Set(baseline.keys)
        let first = try await probe(targets)
        let failed = TuningEndpoint.regressions(from: baseline, to: first)
        guard !failed.isEmpty else { return }
        let retry = try await probe(failed)
        let confirmed = TuningEndpoint.regressions(from: baseline, to: retry).intersection(failed)
        guard confirmed.isEmpty else {
            let names = confirmed.map(\.rawValue).sorted().joined(separator: "、")
            throw ClashLiveFailure.rejected("\(names) 连续两次检测到访问异常。")
        }
    }

    func apply(
        _ mode: TuningMode, vpn: any TuningConnection,
        defaults: UserDefaults = .standard,
        probe: @escaping @MainActor (Set<TuningEndpoint>) async -> TuningEndpoint.Report = { await TuningEndpoint.probe($0) },
        detectLeak: @escaping @MainActor () async -> Bool = { await DualStackProbe.checkIPv6Leak() }
    ) async {
        guard !running, let profile = vpn.library.selectedProfile else { return }
        running = true
        defer { running = false }
        profileID = profile.id
        failure = nil
        progress = "正在检测调优前的连接…"
        let id = profile.id
        let original = profile.overrides ?? .empty
        let global = vpn.library.overrides
        let tunnel = TuningTunnelSettings(defaults: defaults)
        let current = AntiBanTuning.readState(overrides: original, tunnel: .current(defaults: defaults))
        let traffic = vpn.library.trafficMode
        let node = traffic == .rule ? AntiBanTuning.preferredStaticNode(for: profile) : nil
        var candidate: ConfigurationOverrides?
        var writtenTunnel: TuningTunnelSettings?
        do {
            try requireConnection(vpn, id: id)
            guard profile.resolvedEngine == .clash else { throw PrototypeError.missingConfiguration }
            async let before = probe(Set(TuningEndpoint.allCases))
            // A previous strict mode hides the IPv6 path until the tunnel restarts.
            let recheckIPv6 = mode == .balanced && tunnel.ipv6 == "disabled" && tunnel.query == "ipv4-only"
            let leak = mode == .balanced && !recheckIPv6 ? await detectLeak() : false
            let baseline = await before.filter { $0.value != .offline }
            guard !baseline.isEmpty else {
                throw ClashLiveFailure.rejected("没有可对照的服务，未修改配置。")
            }
            try requireConnection(vpn, id: id)
            guard let latest = vpn.library.selectedProfile, latest.overrides == profile.overrides,
                  latest.selectedOutboundName == profile.selectedOutboundName,
                  latest.clashRevision == profile.clashRevision, vpn.library.overrides == global,
                  traffic == vpn.library.trafficMode, TuningTunnelSettings(defaults: defaults) == tunnel else {
                throw ClashLiveFailure.rejected("检测期间配置已变化，请重试。")
            }
            func install(ipv6Leak: Bool) async throws {
                let settings = mode.settings(from: current, node: node, ipv6Leak: ipv6Leak)
                let overrides = AntiBanTuning.apply(settings, to: original)
                let previous = candidate ?? original
                guard (vpn.library.selectedProfile?.overrides ?? .empty) == previous,
                      TuningTunnelSettings(defaults: defaults) == (writtenTunnel ?? tunnel) else {
                    throw ClashLiveFailure.rejected("配置或隧道设置已变化。")
                }
                progress = "正在应用\(mode.rawValue)模式…"
                if overrides != previous {
                    do {
                        try await vpn.saveOverrides(overrides, profileID: id)
                    } catch {
                        // A failed restart may happen after persistence.
                        if vpn.library.selectedProfile?.overrides == overrides { candidate = overrides }
                        throw error
                    }
                }
                candidate = overrides
                guard vpn.library.selectedProfileID == id,
                      TuningTunnelSettings(defaults: defaults) == (writtenTunnel ?? tunnel) else {
                    throw ClashLiveFailure.rejected("配置或隧道设置已变化。")
                }
                if AntiBanTuning.applyTunnelOptions(settings, defaults: defaults) {
                    writtenTunnel = TuningTunnelSettings(defaults: defaults)
                    progress = "正在重连以应用 IPv6 设置…"
                    try await Self.reconnect(vpn, id: id)
                }
                try await waitForConnection(vpn, id: id)
            }
            try await install(ipv6Leak: leak)
            if recheckIPv6 {
                progress = "正在复查 IPv6 出口…"
                let detected = await detectLeak()
                try requireConnection(vpn, id: id)
                if detected { try await install(ipv6Leak: true) }
            }
            var retry = false
            try await Self.verify(baseline: baseline) { targets in
                progress = retry ? "正在复测异常服务…" : "正在验证调优后的连接…"
                try await Task.sleep(for: retry ? .seconds(2) : .milliseconds(800))
                retry = true
                try requireConnection(vpn, id: id)
                let result = await probe(targets)
                try requireConnection(vpn, id: id)
                guard (vpn.library.selectedProfile?.overrides ?? .empty) == candidate,
                      vpn.library.selectedProfile?.selectedOutboundName == profile.selectedOutboundName,
                      vpn.library.overrides == global, vpn.library.trafficMode == traffic,
                      TuningTunnelSettings(defaults: defaults) == (writtenTunnel ?? tunnel) else {
                    throw ClashLiveFailure.rejected("验证期间网络设置已变化。")
                }
                return result
            }
            progress = "已应用\(mode.rawValue)模式，\(baseline.count)/\(TuningEndpoint.allCases.count) 个入口可对照，未发现持续恶化。"
        } catch {
            let reason = error.localizedDescription
            progress = nil
            guard let candidate else { failure = reason; return }
            progress = "正在恢复调优前的设置…"
            do {
                let tunnelChanged = writtenTunnel.map { TuningTunnelSettings(defaults: defaults) != $0 } ?? false
                if writtenTunnel != nil && !tunnelChanged { tunnel.restore(defaults: defaults) }
                guard let stored = vpn.library.profiles.first(where: { $0.id == id }) else {
                    throw PrototypeError.missingConfiguration
                }
                let saved = stored.overrides ?? .empty
                if saved != original {
                    guard saved == candidate else {
                        throw ClashLiveFailure.rejected("配置已被修改，无法自动覆盖。")
                    }
                    if vpn.isRunningProfile(id), vpn.status != .connected {
                        try await vpn.disconnectForTermination(timeout: .seconds(15))
                    }
                    try await vpn.saveOverrides(original, profileID: id)
                }
                guard !tunnelChanged else {
                    throw ClashLiveFailure.rejected("隧道设置已被修改，未自动覆盖。")
                }
                if vpn.library.selectedProfileID == id, writtenTunnel != nil || !vpn.isActive {
                    try await Self.reconnect(vpn, id: id)
                    try await waitForConnection(vpn, id: id)
                }
                failure = "\(reason) 已恢复调优前的设置。"
            } catch {
                failure = "\(reason) 自动恢复未完成，请检查配置并重连。\(error.localizedDescription)"
            }
            progress = nil
        }
    }
}
