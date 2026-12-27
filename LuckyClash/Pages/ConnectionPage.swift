import NetworkExtension
import SwiftUI
#if !os(macOS)
import UIKit
#endif

struct ConnectionPage: View {
    @Environment(\.openURL) private var openURL
    @AppStorage("tunnelDisclosureVersion") private var disclosureVersion = 0
    @AppStorage("hideOutboundIP") private var hideOutboundIP = false
    @State private var showingDisclosure = false
    @State private var showingOutboundIP = false
    @State private var showingServiceStatus = false
    @State private var detection = OutboundIPDetection()
    @State private var services = ServiceAvailability()
    @State private var dualStack = DualStackDetection()

    let vpn: PrototypeVPN
    var onImportFile: () -> Void
    var onPaste: () -> Void
    var onImportURL: () -> Void
    var onImportQR: () -> Void
    var onShowDetail: (UUID) -> Void
    var onDelete: (Profile) -> Void
    var onShowProfiles: () -> Void

    var body: some View {
        NavigationStack {
            PlatformGroupedContent {
                #if os(macOS)
                Section {
                    HStack(spacing: 16) {
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 64, height: 64)
                            .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 15))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("VPN").font(.system(size: 20, weight: .semibold))
                            Text("管理代理连接、当前配置与网络出口。")
                                .font(.platformCallout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                }
                #endif
                Section {
                    if vpn.library.profiles.isEmpty {
                        Button("导入配置", systemImage: "document.badge.plus") {
                            onImportFile()
                        }
                    } else {
                        ForEach(vpn.library.profiles) { profile in
                            profileRow(profile)
                        }
                    }
                } header: {
                    HStack {
                        Text("配置")
                        Spacer()
                        if !vpn.library.profiles.isEmpty {
                            Button {
                                Task { await vpn.updateAll() }
                            } label: {
                                if vpn.updatingProfileID != nil {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("全部更新")
                            .accessibilityIdentifier("update-all")
                            .disabled(
                                vpn.busy || vpn.switchingProfile
                                    || !vpn.library.profiles.contains { $0.sourceURL != nil }
                            )
                        }
                    }
                } footer: {
                    if vpn.library.profiles.isEmpty {
                        Text("从右上角添加配置，或点击上方按钮导入。导入并选择一个配置后才能连接。")
                    }
                }

                if vpn.library.selectedProfile != nil {
                    Section {
                        Toggle(isOn: connectionBinding) {
                            if let connectionProgress {
                                ProgressView(connectionProgress)
                                    .controlSize(.small)
                            } else {
                                Label(VPNStatusText.status(vpn), systemImage: "bolt.shield")
                            }
                        }
                        .disabled(connectToggleDisabled)
                        .accessibilityIdentifier("connect-vpn")
                        if let preparation = vpn.preparingGeodata {
                            Button("取消准备 Geo 资源", role: .cancel) { preparation.cancel() }
                        }
                        if vpn.issue == .permission {
                            if let message = vpn.message {
                                Text(message)
                                    .font(.platformFootnote)
                                    .foregroundStyle(.secondary)
                            }
                            recovery(.permission)
                        }
                    }
                }

                if vpn.isActive, let profile = vpn.library.selectedProfile {
                    currentNodeSection(profile)
                    Section {
                        TrafficCardView(vpn: vpn)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }

                networkDetectionSection

                if let issue = vpn.issue, issue != .storage,
                   issue != .permission || vpn.library.selectedProfile == nil {
                    Section("恢复") {
                        recovery(issue)
                    }
                }
            }
            #if os(macOS)
            .navigationTitle("连接")
            #else
            .navigationTitle("LuckyClash")
            #endif
            .toolbar {
                #if os(macOS)
                if #available(macOS 26, *) {
                    ToolbarItem(placement: .platformTrailing) {
                        addProfileMenu
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .platformTrailing) {
                        addProfileMenu
                    }
                }
                #else
                ToolbarItem(placement: .platformTrailing) {
                    addProfileMenu
                }
                #endif
            }
            .alert("VPN 数据使用", isPresented: $showingDisclosure) {
                Button("取消", role: .cancel) {}
                Button("同意并连接") {
                    disclosureVersion = 1
                    Task { await vpn.connect() }
                }
            } message: {
                Text(AppDisclosure.text)
            }
            .sheet(isPresented: $showingOutboundIP) {
                OutboundIPDetailView(detection: detection)
            }
            .onAppear { refreshDetectionIfNeeded() }
            .onChange(of: vpn.status) { _, status in
                services.cancel()
                dualStack.cancel()
                refreshDetection(after: status)
            }
            .onChange(of: vpn.routeRevision) { _, _ in
                services.cancel()
                dualStack.cancel()
                guard !isRunningForPreviews else { return }
                detection.invalidate()
                if vpn.routeChangesInFlight == 0, [.connected, .disconnected].contains(vpn.status) {
                    detection.refreshForRouteChange()
                }
            }
        }
    }

    private var addProfileMenu: some View {
        Menu {
            Button {
                onImportFile()
            } label: {
                Label("从文件导入", systemImage: "document.badge.plus")
            }
            Button {
                onPaste()
            } label: {
                Label("粘贴配置", systemImage: "clipboard")
            }
            Button {
                onImportURL()
            } label: {
                Label("从 URL 导入", systemImage: "link")
            }
            #if !os(macOS)
            Button {
                onImportQR()
            } label: {
                Label("二维码导入", systemImage: "qrcode.viewfinder")
            }
            #endif
        } label: {
            Image(systemName: "plus.circle")
                .font(.title3)
                .accessibilityLabel("添加配置")
                .accessibilityIdentifier("add-profile")
        }
        .disabled(vpn.busy || vpn.switchingProfile)
    }

    private func profileRow(_ profile: Profile) -> some View {
        let selected = vpn.library.selectedProfileID == profile.id
        return Button {
            vpn.select(profileID: profile.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name)
                        .foregroundStyle(.primary)
                    Text(vpn.updatingProfileID == profile.id ? "正在更新…" : profileSubtitle(profile))
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if vpn.updatingProfileID != profile.id,
                       let updated = profile.subscription?.lastUpdated {
                        Text("已更新于 \(updated.formatted(date: .abbreviated, time: .shortened))")
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if vpn.updatingProfileID == profile.id {
                    ProgressView()
                        .controlSize(.small)
                } else if let node = profile.selectedNode,
                   let delay = vpn.latencyValue(for: node.name, profileID: profile.id) {
                    Text("\(delay) ms")
                        .font(.platformCaption.monospacedDigit())
                        .foregroundStyle(delayColor(delay))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!vpn.canSelectProfile)
        .accessibilityIdentifier("profile-\(profile.name)")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if profile.sourceURL != nil {
                Button {
                    Task { await vpn.update(profile) }
                } label: {
                    Label("更新", systemImage: "arrow.clockwise")
                }
                .tint(.blue)
                .disabled(!vpn.canUpdateProfile(profile.id))
            }
            Button {
                onShowDetail(profile.id)
            } label: {
                Label("详情", systemImage: "info.circle")
            }
            .tint(.indigo)
            Button(role: .destructive) {
                onDelete(profile)
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(!vpn.canRemoveProfile(profile.id))
        }
        .contextMenu {
            if profile.sourceURL != nil {
                Button {
                    Task { await vpn.update(profile) }
                } label: {
                    Label("更新", systemImage: "arrow.clockwise")
                }
                .disabled(!vpn.canUpdateProfile(profile.id))
            }
            Button {
                onShowDetail(profile.id)
            } label: {
                Label("详情", systemImage: "info.circle")
            }
            ProfileShareLink(profile: profile) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                onDelete(profile)
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(!vpn.canRemoveProfile(profile.id))
        }
    }

    private func profileSubtitle(_ profile: Profile) -> String {
        var parts: [String] = []
        if let name = profile.selectedOutboundName {
            parts.append(name)
        }
        if let group = profile.clashGroup, !group.isEmpty {
            parts.append(group)
        }
        if let host = profile.sourceURL?.host() {
            parts.append(host)
        } else {
            parts.append("本地配置")
        }
        return parts.joined(separator: " · ")
    }

    private func delayColor(_ delay: Int) -> Color {
        switch delay {
        case ..<100: .green
        case ..<250: .orange
        default: .red
        }
    }

    private var connectionBinding: Binding<Bool> {
        Binding(
            get: { vpn.isActive },
            set: { on in
                if on {
                    if disclosureVersion == 1 {
                        Task { await vpn.connect() }
                    } else {
                        showingDisclosure = true
                    }
                } else {
                    vpn.disconnect()
                }
            }
        )
    }

    private var connectToggleDisabled: Bool {
        if vpn.library.selectedProfile == nil { return true }
        return vpn.switchingProfile || vpn.busy || (vpn.isActive && !vpn.canStop)
    }

    private var connectionProgress: String? {
        if vpn.switchingProfile || vpn.connectionPreparation != nil || vpn.requestingConnection
            || (vpn.isActive && !vpn.canStop)
            || [.connecting, .reasserting, .disconnecting].contains(vpn.status) {
            return VPNStatusText.status(vpn)
        }
        return nil
    }

    private var modeBinding: Binding<TrafficMode> {
        Binding(
            get: { vpn.library.trafficMode },
            set: { vpn.setMode($0) }
        )
    }

    private var modeExplanation: String {
        let text = vpn.library.trafficMode.explanation
        return vpn.isActive ? text + " 连接中切换会立即应用到当前连接。" : text
    }

    private func serviceDescription(_ result: ServiceAvailabilityResult) -> String {
        let status: String
        switch result.status {
        case .reachable: status = "可用"
        case .challenged: status = "触发质询"
        case .restricted: status = "受限/拦截"
        case .unavailable: status = "连接失败"
        case .unknown: status = "状态待确认"
        }
        var parts = [status]
        if let region = result.region, !region.isEmpty { parts.append(region) }
        if let latency = result.latency { parts.append("\(latency) ms") }
        return parts.joined(separator: " · ")
    }

    private var serviceSummaryText: String {
        let total = ServiceTarget.allCases.count
        if services.isChecking {
            return services.results.isEmpty ? "检测中…" : "检测中 \(services.results.count)/\(total)"
        }
        if services.results.isEmpty {
            return "未检测"
        }
        let reachable = services.results.values.filter { $0.status == .reachable }.count
        return "\(reachable)/\(total) 可连接"
    }

    @ViewBuilder private func currentNodeSection(_ profile: Profile) -> some View {
        Section {
            Picker("分流模式", selection: modeBinding) {
                                ForEach(TrafficMode.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .disabled(vpn.busy || vpn.switchingProfile)
                            .accessibilityIdentifier("mode-picker")
            Button {
                guard vpn.canSwitchNodes(for: profile.id) else { return }
                onShowProfiles()
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentStrategyText(profile))
                            .foregroundStyle(.primary)
                        Text(nodeSubtitle(profile))
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let node = profile.selectedNode {
                        LatencyBadge(
                            state: vpn.latencyState(for: node.name, profileID: profile.id)
                        )
                    }
                    Image(systemName: "chevron.right")
                        .font(.platformCaption)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("current-node")
            .contextMenu { currentNodeLatencyAction(profile) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                currentNodeLatencyAction(profile)
            }
            HStack {
                LabeledContent("内核内存", value: vpn.network.memoryFootprint.map { VPNStatusText.bytes($0) } ?? "暂不可用")
                Button("释放", systemImage: "trash") { vpn.freeTunnelMemory() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(vpn.status != .connected)
                    .padding(.leading, 4)
            }
        } header: {
            Text("当前节点")
        }
    }

    private func currentStrategyText(_ profile: Profile) -> String {
        if vpn.library.trafficMode == .direct { return "直连" }
        if let root = vpn.library.trafficMode == .global ? "GLOBAL" : profile.clashGroup {
            let chain = vpn.strategyChain(from: root, profile: profile)
            if chain.count > 1 { return chain.joined(separator: " → ") }
        }
        return profile.selectedOutboundName ?? "未选择节点"
    }

    @ViewBuilder private func currentNodeLatencyAction(_ profile: Profile) -> some View {
        if let node = profile.selectedNode, node.type != "auto" {
            Button {
                Task { await vpn.testLatency(nodeNames: [node.name]) }
            } label: {
                Label("测试延迟", systemImage: "speedometer")
            }
            .disabled(vpn.busy || vpn.latencyTesting)
        }
    }

    // MARK: - Network detection

    private var isRefreshingNetworkDetection: Bool {
        detection.isChecking || services.isChecking || dualStack.isChecking
    }

    private func refreshNetworkDetection() {
        guard !PlatformEnvironment.isTesting else { return }
        detection.refresh()
        services.refresh()
        dualStack.refresh()
    }

    private var riskAssessment: BanRiskAssessment {
        let profile = vpn.library.selectedProfile
        let activeGroupName = profile?.clashGroup
        let group = activeGroupName.flatMap { name in
            profile?.clashGroups?.first { $0.name == name }
        }
        let hasFixed = profile.flatMap { p in
            activeGroupName.flatMap { vpn.fixedMember(in: $0, profile: p) }
        } != nil
        let profileSnapshot = profile.map { _ in
            ProfileRiskSnapshot(
                trafficMode: vpn.library.trafficMode,
                activeGroupName: activeGroupName,
                activeGroupType: group?.type,
                hasFixedMember: hasFixed
            )
        }
        return BanRiskEvaluator.evaluate(
            outbound: detection.report,
            recentCountries: detection.recentCountryCodes,
            dualStack: dualStack.report,
            services: services.results,
            overrides: profile?.overrides ?? vpn.library.overrides ?? .empty,
            tunnel: TunnelRiskSnapshot.current(),
            profile: profileSnapshot
        )
    }

    private func riskColor(_ level: BanRiskAssessment.Level) -> Color {
        switch level {
        case .low: .green
        case .medium: .orange
        case .high: .red
        }
    }

    @ViewBuilder private var networkDetectionSection: some View {
        Section {
            if let report = detection.report {
                Button {
                    showingOutboundIP = true
                } label: {
                    detectionRow(report)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("network-detection")

                if let failure = detection.failure {
                    Text("上次检测失败：\(failure.localizedDescription)")
                        .font(.platformCaption)
                        .foregroundStyle(.orange)
                }
            } else if let failure = detection.failure {
                VStack(alignment: .leading, spacing: 6) {
                    Label("检测失败", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(failure.localizedDescription)
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                    Button("重新检测") { detection.refresh() }
                        .font(.platformCallout)
                        .disabled(detection.isChecking || vpn.routeChangesInFlight > 0)
                }
            } else {
                HStack(spacing: 8) {
                    if detection.isChecking {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(detection.isChecking ? "正在检测出口 IP…" : "尚未检测")
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                BanRiskAuditView(
                    vpn: vpn,
                    detection: detection,
                    services: services,
                    dualStack: dualStack
                )
            } label: {
                let assessment = riskAssessment
                HStack(spacing: 10) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .foregroundStyle(riskColor(assessment.level))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 封号风险与调优")
                            .foregroundStyle(.primary)
                        Text(
                            assessment.actionableRemediations.isEmpty
                                ? "查看 Claude / ChatGPT 探测与双栈检测"
                                : "可优化 \(assessment.actionableRemediations.count) 项防风控配置"
                        )
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(assessment.level.title)
                        .font(.platformCaption.weight(.semibold))
                        .foregroundStyle(riskColor(assessment.level))
                }
            }
            .accessibilityIdentifier("ban-risk-audit")

            DisclosureGroup(isExpanded: $showingServiceStatus) {
                ForEach(ServiceTarget.allCases) { target in
                    HStack {
                        Text(target.displayName)
                        Spacer()
                        if let result = services.results[target] {
                            Text(serviceDescription(result))
                                .foregroundStyle(result.status == .restricted || result.status == .challenged ? .orange : .secondary)
                                .font(.platformCaption)
                        } else {
                            Text(services.isChecking ? "检测中…" : "未检测")
                                .foregroundStyle(.secondary)
                                .font(.platformCaption)
                        }
                    }
                }
            } label: {
                HStack {
                    Text("服务状态")
                        .foregroundStyle(.primary)
                    Spacer()
                    if services.isChecking {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(serviceSummaryText)
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("service-status")
        } header: {
            HStack {
                Text("网络检测")
                Spacer()
                Button {
                    refreshNetworkDetection()
                } label: {
                    if isRefreshingNetworkDetection {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isRefreshingNetworkDetection || vpn.routeChangesInFlight > 0)
                .accessibilityLabel("重新检测网络与服务状态")
                .accessibilityIdentifier("refresh-network-detection")
            }
        } footer: {
            Text("检测当前出口 IP、IPv4/IPv6 双栈一致性、AI 服务风控状态与地区限制，结果取决于当前路由。")
        }
    }

    private func detectionRow(_ report: OutboundIPReport) -> some View {
        HStack(spacing: 12) {
            Text(report.countryCode ?? "—")
                .font(.platformCaption2.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 26)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityLabel(report.countryName.isEmpty ? "未知地区" : report.countryName)
            VStack(alignment: .leading, spacing: 3) {
                Text(hideOutboundIP ? "••••••••" : report.ip)
                    .font(.platformCallout.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.7)
                Text(detectionSubtitle(report))
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text("质量 \(report.quality.title)")
                    .font(.platformCaption.weight(.semibold))
                    .foregroundStyle(detectionColor(report.quality))
                Text(report.kind.title)
                    .font(.platformCaption2)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.platformCaption)
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func detectionSubtitle(_ report: OutboundIPReport) -> String {
        var parts: [String] = []
        if !report.countryName.isEmpty { parts.append(report.countryName) }
        if let organization = report.organization, !organization.isEmpty {
            parts.append(organization)
        }
        if !report.flags.isEmpty { parts.append(report.flags.joined(separator: "/")) }
        if parts.isEmpty { parts.append("第三方查询") }
        return parts.joined(separator: " · ")
    }

    private func detectionColor(_ quality: OutboundIPReport.Quality) -> Color {
        switch quality {
        case .good: .green
        case .normal: .secondary
        case .risky: .red
        }
    }

    private var networkDetectionFooter: String {
        let origin = vpn.isActive
            ? "检测经当前 VPN 路由发起，反映当前流量出口。"
            : "未连接 VPN，检测反映当前普通网络出口。"
        return origin + "由第三方 IP 查询服务提供，结果仅供参考，且只保留在内存中。"
    }

    private func refreshDetectionIfNeeded() {
        guard !isRunningForPreviews, vpn.routeChangesInFlight == 0 else { return }
        detection.refreshIfStale()
    }

    private func refreshDetection(after status: NEVPNStatus) {
        guard !isRunningForPreviews else { return }
        detection.invalidate()
        if vpn.routeChangesInFlight == 0, [.connected, .disconnected].contains(status) {
            detection.refreshForRouteChange()
        }
    }

    private var isRunningForPreviews: Bool {
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" || PlatformEnvironment.isTesting
    }

    private func nodeSubtitle(_ profile: Profile) -> String {
        var parts: [String] = []
        if profile.clashSelectedMember == nil, let type = profile.selectedNode?.type, !type.isEmpty {
            parts.append(type)
        }
        if let group = profile.clashGroup, !group.isEmpty {
            parts.append(group)
        }
        if parts.isEmpty {
            parts.append("轻点切换节点")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func recovery(_ issue: PrototypeVPN.Issue) -> some View {
        switch issue {
        case .permission:
            Button("打开系统设置", systemImage: "gearshape") {
                #if os(macOS)
                if let url = URL(string: "x-apple.systempreferences:com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension") { openURL(url) }
                #else
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                #endif
            }
        case .configuration:
            Button("前往配置", systemImage: "folder") { onShowProfiles() }
        case .remote:
            Button("重试连接", systemImage: "arrow.clockwise") {
                Task { await vpn.connect() }
            }
            .disabled(vpn.busy || vpn.isActive)
        case .storage:
            EmptyView()
        }
    }
}

enum AppDisclosure {
    #if os(macOS)
    static let text = "LuckyClash 将配置和凭据保存在本机。纳入 VPN 路由的 IP 流量和 DNS 请求由所选远端转发，系统网络例外可走普通网络。连接需要允许网络系统扩展和 VPN 配置。断开后恢复普通网络。网络页的连接与日志只保留在内存中。LuckyClash 不上传配置、流量或诊断。"
    #else
    static let text = "LuckyClash 将配置和凭据保存在本机。纳入系统 VPN 路由的 IP 流量和 DNS 请求由你选择的远端转发。远端地址和 iOS 系统例外可走普通网络。断开后，iOS 可能恢复普通网络访问。网络页的连接与日志只保留在内存中。LuckyClash 不上传配置、流量或诊断。"
    #endif
}
