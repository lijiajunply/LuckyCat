import NetworkExtension
import SwiftUI

/// Dedicated AI ban-risk audit & anti-ban tuning screen available on both iOS
/// and macOS. Pairs live network/service probes with actionable Clash override
/// & TUN knobs that reduce the risk of Claude/OpenAI/Gemini account flags.
struct BanRiskAuditView: View {
    @Environment(\.openURL) private var openURL
    let vpn: PrototypeVPN
    let detection: OutboundIPDetection
    let services: ServiceAvailability
    let dualStack: DualStackDetection

    @AppStorage("hideOutboundIP") private var hideOutboundIP = false
    @State private var tuning = AntiBanTuningState(
        blockIPv6Leak: false,
        hardenDNS: false,
        dnsPreset: .keepConfig,
        enableSniffer: false,
        blockQUIC: false,
        blockSTUNLeak: false,
        pinnedNodes: [:]
    )
    @State private var mode: TuningMode = .defaultMode
    @State private var saving = false
    @State private var hydrated = false
    @State private var pendingSave: AntiBanTuningState?
    @State private var confirmUnpinAll = false
    @State private var showGeneralServices = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var needsReconnectForTUN = false

    private var selectedProfile: Profile? {
        vpn.library.selectedProfile
    }

    private var globalOverrides: ConfigurationOverrides {
        vpn.library.overrides ?? .empty
    }

    private var profileOverrides: ConfigurationOverrides {
        selectedProfile?.overrides ?? .empty
    }

    /// Detects legacy global AI pinning rules or foreign DoH nameservers left
    /// over from an earlier version that can break other profiles on switch.
    private var hasLegacyGlobalConflict: Bool {
        AntiBanTuning.hasAIPinningRules(in: globalOverrides)
            || AntiBanDNSPreset.detect(from: globalOverrides.nameservers) != .keepConfig
    }

    private var canRestoreCompatibility: Bool {
        tuning != AntiBanTuning.compatible(from: tuning)
            || AntiBanDNSPreset.detect(from: profileOverrides.nameservers) != .keepConfig
            || profileOverrides.proxyServerNameservers == AntiBanTuning.directProxyServerNameservers
            || (tunnelSnapshot.ipv6Mode == "disabled" && tunnelSnapshot.queryMode == "ipv4-only")
    }

    private var tunnelSnapshot: TunnelRiskSnapshot {
        TunnelRiskSnapshot.current()
    }

    private var profileSnapshot: ProfileRiskSnapshot? {
        guard let profile = selectedProfile else { return nil }
        let activeGroupName = profile.clashGroup
        let group = activeGroupName.flatMap { name in
            profile.clashGroups?.first { $0.name == name }
        }
        let hasFixed = activeGroupName.flatMap { vpn.fixedMember(in: $0, profile: profile) } != nil
        return ProfileRiskSnapshot(
            trafficMode: vpn.library.trafficMode,
            activeGroupName: activeGroupName,
            activeGroupType: group?.type,
            hasFixedMember: hasFixed
        )
    }

    private var assessment: BanRiskAssessment {
        BanRiskEvaluator.evaluate(
            outbound: detection.report,
            recentCountries: detection.recentCountryCodes,
            dualStack: dualStack.report,
            services: services.results,
            overrides: profileOverrides,
            tunnel: tunnelSnapshot,
            profile: profileSnapshot
        )
    }

    private var isProbing: Bool {
        detection.isChecking || services.isChecking || dualStack.isChecking
    }

    private var staticNodes: [String] {
        AntiBanTuning.staticNodeNames(for: selectedProfile)
    }

    private var hasUnsavedTuning: Bool {
        tuning != AntiBanTuning.readState(overrides: profileOverrides, tunnel: tunnelSnapshot)
    }

    var body: some View {
        ScrollViewReader { proxy in
            PlatformGroupedContent {
                summarySection
                modeSection
                claudeChecklistSection
                findingsSection(proxy: proxy)
                aiServicesSection
                dualStackAndExitSection
                tuningSection
                if !staticNodes.isEmpty || tuning.hasAnyPinnedNode {
                    aiPinningSection
                        .id(RiskRemediation.pinAINodes)
                }
                externalVerificationSection
                generalServicesSection
            }
            #if !os(macOS)
            .platformGroupedList()
            #endif
        }
        .disabled(vpn.tuningTrial.running)
        .navigationTitle("风控检测与调优")
        .platformInlineTitle()
        .toolbar {
            ToolbarItem(placement: .platformTrailing) {
                Button {
                    runFullAudit()
                } label: {
                    if isProbing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isProbing || vpn.routeChangesInFlight > 0)
                .accessibilityLabel("重新全面检测")
            }
        }
        .onAppear {
            syncTuningFromStore()
            if !isProbing, (services.results.isEmpty || dualStack.report == nil) {
                runFullAudit()
            }
        }
        .onChange(of: vpn.status) { _, status in
            if status == .disconnected { needsReconnectForTUN = false }
        }
        .onChange(of: vpn.library.selectedProfileID) { _, _ in
            mode = .defaultMode
            pendingSave = nil
            syncTuningFromStore()
            statusMessage = nil
            errorMessage = nil
        }
        .onChange(of: vpn.tuningTrial.running) { _, running in
            if !running { syncTuningFromStore() }
        }
        .onChange(of: tuning) { _, newValue in
            guard !vpn.tuningTrial.running, hydrated, selectedProfile != nil, hasUnsavedTuning else { return }
            enqueueSave(newValue)
        }
        .onDisappear {
            if !vpn.tuningTrial.running, hydrated, selectedProfile != nil, hasUnsavedTuning {
                enqueueSave(tuning)
            }
        }
    }

    // MARK: - Sections

    private var summarySection: some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: levelIcon(assessment.level))
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(levelColor(assessment.level).gradient, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(assessment.level.title)
                            .font(.headline)
                            .foregroundStyle(levelColor(assessment.level))
                        Text("风险指数 \(assessment.score)/100")
                            .font(.platformCaption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(assessment.summary)
                        .font(.platformFootnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            if let profile = selectedProfile {
                LabeledContent("当前调优配置", value: profile.name)
            } else {
                Text("请先导入并选择一个配置后再保存调优。")
                    .font(.platformFootnote)
                    .foregroundStyle(.secondary)
            }

            if hasLegacyGlobalConflict {
                VStack(alignment: .leading, spacing: 6) {
                    Label("检测到旧版全局规则冲突", systemImage: "exclamationmark.triangle.fill")
                        .font(.platformCallout.weight(.medium))
                        .foregroundStyle(.orange)
                    Text("全局覆写中残留了特定配置的节点锁定规则或国外主 DNS，切换其他订阅配置时会导致内核报错。点击下方按钮一键清理即可恢复。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                    Button("清理旧版全局冲突") {
                        cleanupLegacyGlobalConflict()
                    }
                    .font(.platformCallout.weight(.medium))
                    .disabled(saving || vpn.busy || vpn.switchingProfile)
                }
                .padding(.vertical, 2)
            }

            if !vpn.isActive, selectedProfile != nil, canRestoreCompatibility {
                Button {
                    restoreOfflineCompatibility()
                } label: {
                    Label("离线恢复兼容设置（不检测）", systemImage: "wand.and.stars")
                }
                .disabled(saving || vpn.busy || vpn.switchingProfile)
                Text("撤销当前配置的网络调优，保留 AI 节点锁定。TUN 的 IPv4 限制会对所有配置解除。若仍无法连接，请将对应服务改为「跟随默认分流」。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.platformFootnote)
                    .foregroundStyle(.green)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.platformFootnote)
                    .foregroundStyle(.red)
            }
            if needsReconnectForTUN, vpn.isActive {
                Button {
                    Task { await reconnectForTUN() }
                } label: {
                    Label("重新连接以使 TUN IPv6 设置生效", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(vpn.busy || vpn.switchingProfile)
            }
        } header: {
            Text("综合评估")
        } footer: {
            Text("结合出口 IP 纯净度、IPv4/IPv6 双栈一致性、AI 服务实测风控头与当前分流策略综合评估。")
        }
    }

    private var modeSection: some View {
        Section {
            Picker("调优模式", selection: $mode) {
                ForEach(TuningMode.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text(mode.detail)
                .font(.platformFootnote)
                .foregroundStyle(.secondary)
            if mode != .compatible {
                Text(tuning.hasAnyPinnedNode
                     ? "保留已有的 AI 节点锁定。未锁定的服务继续跟随默认分流。"
                     : "AI 服务继续跟随默认分流。需要固定出口时，请在下方单独选择节点。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            }
            if let profile = selectedProfile, profile.resolvedEngine == .clash,
               vpn.isRunningProfile(profile.id), vpn.status == .connected || vpn.tuningTrial.running {
                Button {
                    let chosen = mode
                    statusMessage = nil
                    errorMessage = nil
                    Task {
                        await vpn.tuningTrial.apply(chosen, vpn: vpn)
                        syncTuningFromStore()
                        if vpn.tuningTrial.failure == nil {
                            needsReconnectForTUN = false
                        }
                        if vpn.status == .connected { runFullAudit() }
                    }
                } label: {
                    Label("应用\(mode.rawValue)模式并检测", systemImage: "checkmark.shield")
                }
                .disabled(saving || needsReconnectForTUN || hasUnsavedTuning || vpn.busy || vpn.switchingProfile || vpn.routeChangesInFlight > 0)
            } else if !vpn.tuningTrial.running {
                Text("请先连接当前 Clash 配置，再应用模式并检测。")
                    .font(.platformFootnote)
                    .foregroundStyle(.secondary)
            }
            if vpn.tuningTrial.profileID == selectedProfile?.id {
                if let progress = vpn.tuningTrial.progress {
                    HStack {
                        if vpn.tuningTrial.running { ProgressView().controlSize(.small) }
                        Text(progress).font(.platformFootnote)
                    }
                }
                if let failure = vpn.tuningTrial.failure {
                    Text(failure).font(.platformFootnote).foregroundStyle(.red)
                }
            }
        } header: {
            Text("调优模式 · 推荐均衡")
        } footer: {
            Text("应用模式前后对比 T3 Code、Codex 等公开 HTTPS 入口，连续两次变差时自动回滚。无法验证登录后的会话。IPv6 设置影响所有配置，变更时会短暂断开并重连。下方手动调整独立保存。")
        }
    }

    private var claudeChecklistSection: some View {
        Section {
            checklistRow(
                title: "出口地区支持",
                value: regionCheckSummary.value,
                severity: regionCheckSummary.severity
            )
            checklistRow(
                title: "IP 类型（住宅 / 机房）",
                value: ipKindCheckSummary.value,
                severity: ipKindCheckSummary.severity
            )
            checklistRow(
                title: "VPN / 代理与滥用标记",
                value: flagCheckSummary.value,
                severity: flagCheckSummary.severity
            )
            checklistRow(
                title: "风险分 / 网段污染",
                value: abuseCheckSummary.value,
                severity: abuseCheckSummary.severity
            )
            checklistRow(
                title: "Claude 多域名出口一致",
                value: splitExitCheckSummary.value,
                severity: splitExitCheckSummary.severity
            )
            checklistRow(
                title: "IPv6 / STUN 泄漏防护",
                value: leakCheckSummary.value,
                severity: leakCheckSummary.severity
            )
        } header: {
            Text("Claude 核心维度自查")
        } footer: {
            Text("参考 ipjudge / cleanip / ipqc / Scamalytics 常见风控维度，帮助你快速判断是否需要更换节点。")
        }
    }

    private func checklistRow(title: String, value: String, severity: RiskSeverity) -> some View {
        HStack {
            Image(systemName: severityIcon(severity))
                .foregroundStyle(severityColor(severity))
                .font(.platformCallout)
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .font(.platformCaption.weight(.medium))
                .foregroundStyle(severity == .safe ? .green : severityColor(severity))
                .multilineTextAlignment(.trailing)
        }
    }

    private var regionCheckSummary: (value: String, severity: RiskSeverity) {
        guard let report = detection.report else { return ("检测中", .advisory) }
        guard let code = report.countryCode else { return ("未知", .advisory) }
        if ServiceTarget.aiRestrictedRegions.contains(code) {
            return ("\(report.countryName)（不支持）", .critical)
        }
        return ("\(report.countryName)（支持）", .safe)
    }

    private var ipKindCheckSummary: (value: String, severity: RiskSeverity) {
        guard let report = detection.report else { return ("检测中", .advisory) }
        switch report.kind {
        case .residential, .mobile, .business:
            return (report.kind.title, .safe)
        case .hosting:
            return ("机房 / Datacenter", .warning)
        case .unknown:
            return ("未明示", .advisory)
        }
    }

    private var flagCheckSummary: (value: String, severity: RiskSeverity) {
        guard let report = detection.report else { return ("检测中", .advisory) }
        if report.isTor || report.isAbuser {
            return (report.flags.joined(separator: " / "), .critical)
        }
        if report.isVPN || report.isProxy {
            return (report.flags.joined(separator: " / "), .warning)
        }
        return ("无标记", .safe)
    }

    private var abuseCheckSummary: (value: String, severity: RiskSeverity) {
        guard let report = detection.report else { return ("检测中", .advisory) }
        if let score = report.riskScore {
            if score >= 60 { return ("风险分 \(score)/100（高危）", .critical) }
            if score > 20 { return ("风险分 \(score)/100（偏高）", .warning) }
            return ("风险分 \(score)/100（低）", .safe)
        }
        if let level = report.networkAbuseLevel {
            let sev: RiskSeverity = switch level {
            case .veryHigh: .critical
            case .high: .warning
            case .elevated: .advisory
            case .low, .veryLow: .safe
            }
            return ("网段污染：\(level.title)", sev)
        }
        return ("暂无评分", .advisory)
    }

    private var splitExitCheckSummary: (value: String, severity: RiskSeverity) {
        guard let ds = dualStack.report else { return ("检测中", .advisory) }
        if ds.hasAnthropicSplitExit {
            return (ds.hasAnthropicRegionSplit ? "跨地区分裂" : "多出口分裂", .critical)
        }
        if ds.domainExits.isEmpty { return ("未获取", .advisory) }
        return ("出口一致", .safe)
    }

    private var leakCheckSummary: (value: String, severity: RiskSeverity) {
        guard let ds = dualStack.report else { return ("检测中", .advisory) }
        let mainIP = detection.report?.ip ?? ds.ipv4?.ip
        let stunLeaked = ds.domesticSTUN?.externalIP != nil && mainIP != nil && ds.domesticSTUN?.externalIP != mainIP
        if ds.hasIPv6Leak || stunLeaked {
            return (stunLeaked ? "STUN 泄漏" : "IPv6 泄漏", .critical)
        }
        if ds.hasRegionMismatch {
            return ("IPv4/IPv6 不一致", .warning)
        }
        return ("未发现泄漏", .safe)
    }

    private func findingsSection(proxy: ScrollViewProxy) -> some View {
        Section("风险诊断明细") {
            if assessment.findings.isEmpty {
                Text(isProbing ? "正在收集检测数据…" : "暂无风险项")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(assessment.findings) { finding in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Image(systemName: severityIcon(finding.severity))
                                .foregroundStyle(severityColor(finding.severity))
                                .font(.platformCallout)
                            Text(finding.title)
                                .font(.platformCallout.weight(.medium))
                            Spacer(minLength: 6)
                            Text(finding.severity.title)
                                .font(.platformCaption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(severityColor(finding.severity).opacity(0.14), in: Capsule())
                                .foregroundStyle(severityColor(finding.severity))
                        }
                        Text(finding.detail)
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                        if let remediation = finding.remediation, finding.severity >= .advisory {
                            Button(remediationButtonTitle(remediation)) {
                                applySingleRemediation(remediation, proxy: proxy)
                            }
                            .font(.platformCaption.weight(.medium))
                            .disabled(saving || vpn.busy || vpn.switchingProfile
                                      || (remediation == .pinAINodes && staticNodes.isEmpty && !tuning.hasAnyPinnedNode))
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var aiServicesSection: some View {
        Section {
            ForEach(ServiceTarget.aiTargets) { target in
                serviceRow(target)
            }
        } header: {
            HStack {
                Text("AI 服务风控探测")
                Spacer()
                if services.isChecking {
                    ProgressView().controlSize(.mini)
                }
            }
        } footer: {
            Text("不仅检测地区码，还会识别 Cloudflare 质询、WAF 403 拦截与 API 鉴权可达性。")
        }
    }

    private var dualStackAndExitSection: some View {
        Section("出口与泄漏深度检测") {
            if let report = detection.report {
                LabeledContent("主出口 IP") {
                    Text(hideOutboundIP ? "••••••••" : report.ip)
                        .font(.platformCallout.monospaced())
                        .textSelection(.enabled)
                }
                LabeledContent("类型与地区") {
                    let country = report.countryCode.map { "\(report.countryName)（\($0)）" } ?? report.countryName
                    Text("\(report.kind.title) · \(country.isEmpty ? "未知" : country)")
                }
                if let org = report.organization, !org.isEmpty {
                    LabeledContent("所属组织", value: org)
                }
                if let score = report.riskScore {
                    LabeledContent("IP 风险分", value: "\(score) / 100")
                }
                if let abuse = report.companyAbuserScore ?? report.asnAbuserScore {
                    LabeledContent("网段污染") {
                        let color: Color = switch report.networkAbuseLevel {
                        case .veryHigh: .red
                        case .high, .elevated: .orange
                        default: .green
                        }
                        Text(abuse)
                            .font(.platformCaption)
                            .foregroundStyle(color)
                    }
                }
                if !report.flags.isEmpty {
                    LabeledContent("信誉标记", value: report.flags.joined(separator: "、"))
                }
            } else {
                LabeledContent("主出口 IP", value: detection.isChecking ? "检测中…" : "未获取")
            }

            if let ds = dualStack.report {
                LabeledContent("IPv4 出口") {
                    if let v4 = ds.ipv4 {
                        Text("\(hideOutboundIP ? "••••" : v4.ip)\(v4.countryCode.map { " · \($0)" } ?? "")")
                            .font(.platformCaption.monospaced())
                    } else {
                        Text("不可达").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("IPv6 出口") {
                    if let v6 = ds.ipv6 {
                        Text("\(hideOutboundIP ? "••••" : v6.ip)\(v6.countryCode.map { " · \($0)" } ?? "")")
                            .font(.platformCaption.monospaced())
                            .foregroundStyle(ds.hasIPv6Leak || ds.hasRegionMismatch ? .red : .primary)
                    } else {
                        Text("未连通（无 IPv6 泄漏）").foregroundStyle(.green)
                    }
                }

                // Per-domain AI exit comparison (catches Anthropic split exits!)
                let mainIP = detection.report?.ip ?? ds.ipv4?.ip
                ForEach(AIDomainEndpoint.allCases) { endpoint in
                    if let trace = ds.domainExits[endpoint] {
                        let differsFromMain = mainIP != nil && trace.ip != mainIP
                        let isSplitAnthropic = endpoint.isAnthropic && ds.hasAnthropicSplitExit
                        LabeledContent(endpoint.rawValue) {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("\(hideOutboundIP ? "••••" : trace.ip)\(trace.countryCode.map { " · \($0)" } ?? "")")
                                    .font(.platformCaption.monospaced())
                                    .foregroundStyle(isSplitAnthropic ? .red : (differsFromMain ? .orange : .primary))
                                if isSplitAnthropic {
                                    Text("Anthropic 出口分裂（\(trace.isIPv6 ? "IPv6" : "IPv4")）")
                                        .font(.platformCaption2)
                                        .foregroundStyle(.red)
                                } else if differsFromMain {
                                    Text("与主出口不同")
                                        .font(.platformCaption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }

                if let resolver = ds.dnsResolver {
                    LabeledContent("DNS 解析器") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(hideOutboundIP ? "••••" : resolver.ip)
                                .font(.platformCaption.monospaced())
                            if !resolver.geo.isEmpty {
                                Text(resolver.geo)
                                    .font(.platformCaption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let stun = ds.domesticSTUN {
                    let stunLeaked = stun.externalIP != nil && mainIP != nil && stun.externalIP != mainIP
                    LabeledContent("STUN / WebRTC") {
                        if let stunIP = stun.externalIP {
                            Text(stunLeaked ? "泄漏 \(hideOutboundIP ? "••••" : stunIP)" : "与主出口一致")
                                .font(.platformCaption.monospaced())
                                .foregroundStyle(stunLeaked ? .red : .green)
                        } else {
                            Text("已拦截 / 无泄漏")
                                .font(.platformCaption)
                                .foregroundStyle(.green)
                        }
                    }
                }
            } else {
                LabeledContent("深度出口检测", value: dualStack.isChecking ? "检测中…" : "未检测")
            }

            if detection.recentCountryCodes.count >= 2 {
                LabeledContent("近期地区变化") {
                    Text(detection.recentCountryCodes.joined(separator: " → "))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var tuningSection: some View {
        Section {
            Toggle(isOn: $tuning.blockIPv6Leak) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("防 IPv6 泄漏")
                    Text("所有配置将仅使用 IPv4 查询，可能导致仅支持 IPv6 的服务无法访问。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $tuning.hardenDNS) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("防 DNS 泄漏（Fake-IP + 遵从规则）")
                    Text("代理域名通过代理出口解析 DNS，避免本地直连解析。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            if tuning.hardenDNS {
                Picker("加密 DNS 上游", selection: $tuning.dnsPreset) {
                    ForEach(AntiBanDNSPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
            }
            Toggle(isOn: $tuning.enableSniffer) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("流量嗅探（Sniffer）")
                    Text("识别 TLS/HTTP 真实域名，防止纯 IP 连接绕过 AI 分流。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $tuning.blockQUIC) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("阻断 QUIC（UDP 443）")
                    Text("全局拦截 UDP 443。依赖 QUIC 且不支持 TCP 回退的 App 可能无法连接。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $tuning.blockSTUNLeak) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("防 WebRTC / STUN 泄漏")
                    Text("阻断 UDP 3478 / 19302 与 STUN 域名，防止浏览器暴露真实公网 IP。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                enqueueSave(tuning)
            } label: {
                HStack {
                    if saving {
                        ProgressView().controlSize(.small)
                    }
                    Text(saving ? "正在保存…" : (hasUnsavedTuning ? "立即保存到当前配置" : "已自动同步到当前配置"))
                }
            }
            .disabled(saving || selectedProfile == nil || !hasUnsavedTuning || vpn.busy || vpn.switchingProfile)

            if tuning.blockIPv6Leak || tuning.hardenDNS || tuning.enableSniffer || tuning.blockQUIC || tuning.blockSTUNLeak || tuning.hasAnyPinnedNode
                || hasLegacyGlobalConflict {
                Button("恢复当前配置默认（清除调优）", role: .destructive) {
                    resetAllTuning()
                }
                .disabled(saving || vpn.busy || vpn.switchingProfile)
            }
        } header: {
            Text(selectedProfile.map { "可调配防风控选项 · \($0.name)" } ?? "可调配防风控选项")
        } footer: {
            Text("规则与 DNS 项仅保存到当前配置（不同配置互不干扰），并在连接中热重载；保留你原有的其他自定义覆写规则。")
        }
    }

    private var aiPinningSection: some View {
        let currentMainNode = selectedProfile.flatMap { profile in
            profile.clashGroup.map { vpn.strategyChain(from: $0, profile: profile).last } ?? profile.selectedOutboundName
        }
        return Section {
            ForEach(AIServiceGroup.allCases) { group in
                VStack(alignment: .leading, spacing: 4) {
                    Picker(group.title, selection: pinnedNodeBinding(for: group)) {
                        Text("跟随默认分流").tag("")
                        if let pinned = tuning.pinnedNodes[group], !pinned.isEmpty, !staticNodes.contains(pinned) {
                            Text("\(pinned)（当前配置无此节点）").tag(pinned)
                        }
                        ForEach(staticNodes, id: \.self) { node in
                            Text(node).tag(node)
                        }
                    }
                    if let pinned = tuning.pinnedNodes[group], !pinned.isEmpty {
                        if !staticNodes.contains(pinned) {
                            Text("该节点无效或属于订阅信息项，请改选真实节点或「跟随默认分流」。")
                                .font(.platformCaption2)
                                .foregroundStyle(.red)
                        } else if vpn.library.trafficMode == .rule, let currentMainNode, pinned != currentMainNode {
                            Text("\(group.title) 已锁定到「\(pinned)」，出口 IP 可能与主节点「\(currentMainNode)」不同。")
                                .font(.platformCaption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            Button {
                enqueueSave(tuning)
            } label: {
                HStack {
                    if saving {
                        ProgressView().controlSize(.small)
                    }
                    Text(saving ? "正在保存节点锁定…" : (hasUnsavedTuning ? "立即保存节点锁定" : "节点锁定已自动保存"))
                }
            }
            .disabled(saving || selectedProfile == nil || !hasUnsavedTuning || vpn.busy || vpn.switchingProfile)
            if tuning.hasAnyPinnedNode {
                Button("全部恢复为跟随默认分流") { confirmUnpinAll = true }
                    .disabled(saving || vpn.busy || vpn.switchingProfile)
                    .confirmationDialog("解除当前配置的所有 AI 节点锁定？", isPresented: $confirmUnpinAll, titleVisibility: .visible) {
                        Button("解除全部锁定", role: .destructive) { tuning.pinnedNodes.removeAll() }
                        Button("取消", role: .cancel) {}
                    }
            }
        } header: {
            Text("AI 专用静态节点锁定（仅当前配置）")
        } footer: {
            Text("节点锁定仅在规则模式下生效。锁定后，切换主节点不会改变该服务的出口。选择「跟随默认分流」可恢复配置原有的分流规则。")
        }
    }

    private var externalVerificationSection: some View {
        let currentIP = detection.report?.ip
        return Section {
            externalCheckButton("IPJudge（Claude 专项）", subtitle: "ipjudge.org/en/claude/", urlString: "https://ipjudge.org/en/claude/")
            externalCheckButton("CleanIP（Claude 专项）", subtitle: "cleanip.io/en/claude", urlString: "https://cleanip.io/en/claude")
            externalCheckButton("IPQC（Claude 专项）", subtitle: "ipqc.cc/en/claude", urlString: "https://ipqc.cc/en/claude")
            externalCheckButton(
                "Scamalytics（欺诈分）",
                subtitle: currentIP.map { "scamalytics.com/ip/\($0)" } ?? "scamalytics.com",
                urlString: currentIP.map { "https://scamalytics.com/ip/\($0)" } ?? "https://scamalytics.com"
            )
            externalCheckButton(
                "IPinfo（归属与 ASN）",
                subtitle: currentIP.map { "ipinfo.io/\($0)" } ?? "ipinfo.io",
                urlString: currentIP.map { "https://ipinfo.io/\($0)" } ?? "https://ipinfo.io"
            )
            externalCheckButton("ipapi.is（网段污染）", subtitle: "ipapi.is", urlString: "https://ipapi.is")
        } header: {
            Text("权威网站交叉复核")
        } footer: {
            Text("将在浏览器中经当前 VPN 节点打开，可进一步交叉验证浏览器 WebRTC、TLS 指纹与 Scamalytics 欺诈分。")
        }
    }

    private func externalCheckButton(_ title: String, subtitle: String, urlString: String) -> some View {
        Button {
            if let url = URL(string: urlString) {
                openURL(url)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right.square")
                    .font(.platformCallout)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var generalServicesSection: some View {
        Section {
            DisclosureGroup("通用与流媒体服务", isExpanded: $showGeneralServices) {
                ForEach(ServiceTarget.generalTargets) { target in
                    serviceRow(target)
                }
            }
        }
    }

    // MARK: - Helpers

    private func serviceRow(_ target: ServiceTarget) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(target.displayName)
                    .font(.platformBody)
                if let detail = services.results[target]?.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let result = services.results[target] {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(serviceStatusTitle(result.status))
                        .font(.platformCaption.weight(.semibold))
                        .foregroundStyle(serviceStatusColor(result.status))
                    let meta = [result.region, result.latency.map { "\($0) ms" }]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.platformCaption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(services.isChecking ? "检测中…" : "未检测")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pinnedNodeBinding(for group: AIServiceGroup) -> Binding<String> {
        Binding(
            get: { tuning.pinnedNodes[group] ?? "" },
            set: { value in
                if value.isEmpty {
                    tuning.pinnedNodes.removeValue(forKey: group)
                } else {
                    tuning.pinnedNodes[group] = value
                }
            }
        )
    }

    private func syncTuningFromStore() {
        hydrated = false
        tuning = AntiBanTuning.readState(overrides: profileOverrides, tunnel: tunnelSnapshot)
        hydrated = true
    }

    private func runFullAudit() {
        guard !PlatformEnvironment.isTesting else { return }
        detection.refresh()
        services.refresh()
        dualStack.refresh()
    }

    private func restoreOfflineCompatibility() {
        let recommended = AntiBanTuning.compatible(from: tuning)
        tuning = recommended
        enqueueSave(recommended)
    }

    private func resetAllTuning() {
        let cleared = AntiBanTuningState(
            blockIPv6Leak: false,
            hardenDNS: false,
            dnsPreset: .keepConfig,
            enableSniffer: false,
            blockQUIC: false,
            blockSTUNLeak: false,
            pinnedNodes: [:]
        )
        tuning = cleared
        enqueueSave(cleared)
    }

    private func cleanupLegacyGlobalConflict() {
        vpn.tuningTrial.clearResult()
        saving = true
        statusMessage = nil
        errorMessage = nil
        var cleaned = AntiBanTuning.stripAIPinningRules(from: globalOverrides)
        if AntiBanDNSPreset.detect(from: cleaned.nameservers) != .keepConfig {
            cleaned.nameservers = nil
        }
        Task {
            defer { saving = false }
            do {
                try await vpn.saveOverrides(cleaned, profileID: nil)
                statusMessage = "已清理旧版全局冲突规则，切换其他配置不再报错。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applySingleRemediation(_ remediation: RiskRemediation, proxy: ScrollViewProxy) {
        var next = tuning
        switch remediation {
        case .blockIPv6Leak:
            next.blockIPv6Leak = true
        case .hardenDNS:
            next.hardenDNS = true
            if next.dnsPreset == .keepConfig { next.dnsPreset = .cloudflareDoH }
        case .enableSniffer:
            next.enableSniffer = true
        case .blockSTUNLeak:
            next.blockSTUNLeak = true
        case .pinAINodes:
            withAnimation { proxy.scrollTo(remediation, anchor: .top) }
            return
        }
        tuning = next
        enqueueSave(next)
    }

    /// Coalesces rapid toggle/picker changes so edits made right after applying
    /// recommended settings or right before navigating back are never dropped.
    private func enqueueSave(_ state: AntiBanTuningState) {
        if saving {
            pendingSave = state
            return
        }
        saveTuning(state)
    }

    private func saveTuning(_ state: AntiBanTuningState) {
        vpn.tuningTrial.clearResult()
        guard let profile = selectedProfile else {
            errorMessage = "请先选择一个配置。"
            return
        }
        let targetProfileID = profile.id
        let targetProfileName = profile.name
        saving = true
        statusMessage = nil
        errorMessage = nil

        Task {
            // Wait briefly if a previous VPN override/connect operation is finishing.
            var waited = 0
            while (vpn.busy || vpn.switchingProfile), waited < 20 {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 1
            }

            let latestProfileOverrides = vpn.library.profiles
                .first(where: { $0.id == targetProfileID })?.overrides ?? .empty
            let updatedProfileOverrides = AntiBanTuning.apply(state, to: latestProfileOverrides)
            let latestGlobal = vpn.library.overrides ?? .empty
            let shouldCleanGlobal = AntiBanTuning.hasAIPinningRules(in: latestGlobal)
                || AntiBanDNSPreset.detect(from: latestGlobal.nameservers) != .keepConfig
            let cleanedGlobal: ConfigurationOverrides = {
                var next = AntiBanTuning.stripAIPinningRules(from: latestGlobal)
                if AntiBanDNSPreset.detect(from: next.nameservers) != .keepConfig {
                    next.nameservers = nil
                }
                return next
            }()

            do {
                if shouldCleanGlobal {
                    try await vpn.saveOverrides(cleanedGlobal, profileID: nil)
                }
                try await vpn.saveOverrides(updatedProfileOverrides, profileID: targetProfileID)
                let tunChanged = AntiBanTuning.applyTunnelOptions(state)
                needsReconnectForTUN = vpn.isActive && (needsReconnectForTUN || tunChanged)
                statusMessage = needsReconnectForTUN
                    ? "已保存到「\(targetProfileName)」；TUN IPv6 参数需重连 VPN 后生效。"
                    : "已将防风控配置保存到「\(targetProfileName)」。"
            } catch {
                errorMessage = error.localizedDescription
            }

            saving = false
            if let nextPending = pendingSave {
                pendingSave = nil
                if nextPending != state {
                    saveTuning(nextPending)
                }
            }
        }
    }

    private func reconnectForTUN() async {
        guard let id = selectedProfile?.id else { return }
        do {
            try await TuningTrial.reconnect(vpn, id: id)
            needsReconnectForTUN = !vpn.isActive
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func levelColor(_ level: BanRiskAssessment.Level) -> Color {
        switch level {
        case .low: .green
        case .medium: .orange
        case .high: .red
        }
    }

    private func levelIcon(_ level: BanRiskAssessment.Level) -> String {
        switch level {
        case .low: "checkmark.shield.fill"
        case .medium: "exclamationmark.shield.fill"
        case .high: "xmark.shield.fill"
        }
    }

    private func severityColor(_ severity: RiskSeverity) -> Color {
        switch severity {
        case .safe: .green
        case .advisory: .blue
        case .warning: .orange
        case .critical: .red
        }
    }

    private func severityIcon(_ severity: RiskSeverity) -> String {
        switch severity {
        case .safe: "checkmark.circle.fill"
        case .advisory: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }

    private func serviceStatusTitle(_ status: ServiceAvailabilityResult.Status) -> String {
        switch status {
        case .reachable: "可用"
        case .challenged: "触发质询"
        case .restricted: "受限/拦截"
        case .unavailable: "连接失败"
        case .unknown: "待确认"
        }
    }

    private func serviceStatusColor(_ status: ServiceAvailabilityResult.Status) -> Color {
        switch status {
        case .reachable: .green
        case .challenged: .orange
        case .restricted: .red
        case .unavailable: .secondary
        case .unknown: .secondary
        }
    }

    private func remediationButtonTitle(_ remediation: RiskRemediation) -> String {
        switch remediation {
        case .blockIPv6Leak: "一键开启防 IPv6 泄漏"
        case .hardenDNS: "一键开启防 DNS 泄漏"
        case .enableSniffer: "一键开启流量嗅探"
        case .blockSTUNLeak: "一键开启防 WebRTC / STUN 泄漏"
        case .pinAINodes: staticNodes.isEmpty && !tuning.hasAnyPinnedNode ? "请先选择包含静态节点的配置" : "选择 AI 服务节点"
        }
    }
}

/// Wrapper for entering the audit view from Settings where ConnectionPage's
/// shared detection instances are not in scope.
struct StandaloneBanRiskAuditView: View {
    let vpn: PrototypeVPN
    @State private var detection = OutboundIPDetection()
    @State private var services = ServiceAvailability()
    @State private var dualStack = DualStackDetection()

    var body: some View {
        BanRiskAuditView(
            vpn: vpn,
            detection: detection,
            services: services,
            dualStack: dualStack
        )
    }
}
