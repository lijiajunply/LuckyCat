import NetworkExtension
import SwiftUI

/// Dedicated AI ban-risk audit & anti-ban tuning screen available on both iOS
/// and macOS. Pairs live network/service probes with actionable Clash override
/// & TUN knobs that reduce the risk of Claude/OpenAI/Gemini account flags.
struct BanRiskAuditView: View {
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
        pinnedNodes: [:]
    )
    @State private var saving = false
    @State private var showGeneralServices = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var needsReconnectForTUN = false

    private var currentOverrides: ConfigurationOverrides {
        vpn.library.overrides ?? .empty
    }

    private var tunnelSnapshot: TunnelRiskSnapshot {
        TunnelRiskSnapshot.current()
    }

    private var profileSnapshot: ProfileRiskSnapshot? {
        guard let profile = vpn.library.selectedProfile else { return nil }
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
            overrides: currentOverrides,
            tunnel: tunnelSnapshot,
            profile: profileSnapshot
        )
    }

    private var isProbing: Bool {
        detection.isChecking || services.isChecking || dualStack.isChecking
    }

    private var staticNodes: [String] {
        AntiBanTuning.staticNodeNames(for: vpn.library.selectedProfile)
    }

    private var hasUnsavedTuning: Bool {
        tuning != AntiBanTuning.readState(overrides: currentOverrides, tunnel: tunnelSnapshot)
    }

    var body: some View {
        PlatformGroupedContent {
            summarySection
            findingsSection
            aiServicesSection
            dualStackAndExitSection
            tuningSection
            if !staticNodes.isEmpty {
                aiPinningSection
            }
            generalServicesSection
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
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

            if !assessment.actionableRemediations.isEmpty {
                Button {
                    applyRecommendedTuning()
                } label: {
                    Label("一键应用推荐防风控方案", systemImage: "wand.and.stars")
                }
                .disabled(saving || vpn.busy || vpn.switchingProfile)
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

    private var findingsSection: some View {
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
                                applySingleRemediation(remediation)
                            }
                            .font(.platformCaption.weight(.medium))
                            .disabled(saving || vpn.busy || vpn.switchingProfile)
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
        Section("出口与双栈检测") {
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
                if let score = report.riskScore {
                    LabeledContent("IP 风险分", value: "\(score) / 100")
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
            } else {
                LabeledContent("双栈检测", value: dualStack.isChecking ? "检测中…" : "未检测")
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
                    Text("禁用 TUN IPv6、强制仅 IPv4 查询并关闭 DNS IPv6。")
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
                    Text("强制回落至 TCP/TLS，避免 UDP 出口不一致或不稳定。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                saveTuning(tuning)
            } label: {
                HStack {
                    if saving {
                        ProgressView().controlSize(.small)
                    }
                    Text(hasUnsavedTuning ? "保存并应用调优配置" : "已与当前配置同步")
                }
            }
            .disabled(saving || !hasUnsavedTuning || vpn.busy || vpn.switchingProfile)

            if tuning.blockIPv6Leak || tuning.hardenDNS || tuning.enableSniffer || tuning.blockQUIC || tuning.hasAnyPinnedNode
                || AntiBanDNSPreset.detect(from: currentOverrides.nameservers) != .keepConfig {
                Button("恢复默认配置（清除全部调优）", role: .destructive) {
                    resetAllTuning()
                }
                .disabled(saving || vpn.busy || vpn.switchingProfile)
            }
        } header: {
            Text("可调配防风控选项")
        } footer: {
            Text("规则与 DNS 项会写入全局覆写并在连接中热重载；保留你原有的其他自定义覆写规则。")
        }
    }

    private var aiPinningSection: some View {
        Section {
            ForEach(AIServiceGroup.allCases) { group in
                Picker(group.title, selection: pinnedNodeBinding(for: group)) {
                    Text("跟随默认分流").tag("")
                    ForEach(staticNodes, id: \.self) { node in
                        Text(node).tag(node)
                    }
                }
            }
            Button("保存节点锁定") {
                saveTuning(tuning)
            }
            .disabled(saving || !hasUnsavedTuning || vpn.busy || vpn.switchingProfile)
        } header: {
            Text("AI 专用静态节点锁定")
        } footer: {
            Text("已自动过滤自动测速与负载均衡组。为 Claude / OpenAI 锁定单一静态节点可有效避免跨国 IP 跳变。")
        }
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
        tuning = AntiBanTuning.readState(overrides: currentOverrides, tunnel: tunnelSnapshot)
    }

    private func runFullAudit() {
        guard !PlatformEnvironment.isTesting else { return }
        detection.refresh()
        services.refresh()
        dualStack.refresh()
    }

    private func applyRecommendedTuning() {
        let recommended = AntiBanTuning.recommended(from: tuning)
        tuning = recommended
        saveTuning(recommended)
    }

    private func resetAllTuning() {
        let cleared = AntiBanTuningState(
            blockIPv6Leak: false,
            hardenDNS: false,
            dnsPreset: .keepConfig,
            enableSniffer: false,
            blockQUIC: false,
            pinnedNodes: [:]
        )
        tuning = cleared
        saveTuning(cleared)
    }

    private func applySingleRemediation(_ remediation: RiskRemediation) {
        var next = tuning
        switch remediation {
        case .blockIPv6Leak:
            next.blockIPv6Leak = true
        case .hardenDNS:
            next.hardenDNS = true
            if next.dnsPreset == .keepConfig { next.dnsPreset = .cloudflareDoH }
        case .enableSniffer:
            next.enableSniffer = true
        case .blockQUIC:
            next.blockQUIC = true
        case .pinAINodes:
            if let preferred = staticNodes.first {
                next.pinnedNodes[.claude] = next.pinnedNodes[.claude] ?? preferred
                next.pinnedNodes[.chatGPT] = next.pinnedNodes[.chatGPT] ?? preferred
            }
        }
        tuning = next
        saveTuning(next)
    }

    private func saveTuning(_ state: AntiBanTuningState) {
        saving = true
        statusMessage = nil
        errorMessage = nil
        let tunChanged = AntiBanTuning.applyTunnelOptions(state)
        let updatedOverrides = AntiBanTuning.apply(state, to: currentOverrides)
        Task {
            defer { saving = false }
            do {
                try await vpn.saveOverrides(updatedOverrides, profileID: nil)
                needsReconnectForTUN = tunChanged && vpn.isActive
                statusMessage = needsReconnectForTUN
                    ? "覆写已生效；TUN IPv6 参数需重连 VPN 后生效。"
                    : "防风控配置已保存并应用。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func reconnectForTUN() async {
        vpn.disconnect()
        try? await Task.sleep(for: .milliseconds(600))
        await vpn.connect()
        needsReconnectForTUN = false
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
        case .blockQUIC: "一键阻断 QUIC"
        case .pinAINodes: staticNodes.isEmpty ? "请先选择包含静态节点的配置" : "快速锁定 AI 静态节点"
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
