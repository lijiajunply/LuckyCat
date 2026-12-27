import AppKit
import NetworkExtension
import SwiftUI

struct MacConnectionView: View {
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
    var onShowDetail: (UUID) -> Void
    var onDelete: (Profile) -> Void
    var onShowProfiles: () -> Void
    var onShowInfo: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    heroCard

                    if let issue = vpn.issue, issue != .storage {
                        recoveryBanner(issue)
                    }

                    if vpn.isActive {
                        TrafficCardView(vpn: vpn)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 16) {
                            profilesCard
                            networkDetectionCard
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 680)

                        VStack(alignment: .leading, spacing: 16) {
                            profilesCard
                            networkDetectionCard
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 940)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(MacSurface.canvas)
            .navigationTitle("连接")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        onShowInfo()
                    } label: {
                        Label("连接信息", systemImage: "info.circle")
                    }
                    .help("查看当前连接信息")
                    .accessibilityIdentifier("connection-info")

                    addProfileMenu
                }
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
                    .frame(minWidth: 480, minHeight: 420)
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

    // MARK: - Hero Status & Control Card

    private var heroCard: some View {
        MacCard(padding: 18, highlighted: vpn.status == .connected) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(statusColor.opacity(0.14))
                            .frame(width: 48, height: 48)
                        Image(systemName: vpn.status == .connected ? "bolt.shield.fill" : "bolt.shield")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(VPNStatusText.status(vpn))
                                .font(.title3.weight(.semibold))
                            if vpn.isActive {
                                MacPillBadge(text: vpn.library.trafficMode.title, color: statusColor)
                                if vpn.tunEnabled {
                                    MacPillBadge(text: "TUN", color: .blue)
                                }
                                if vpn.systemProxyApplied {
                                    MacPillBadge(text: "系统代理 :\(vpn.proxyPort)", color: .teal)
                                }
                            }
                        }

                        if let profile = vpn.library.selectedProfile {
                            Button {
                                guard vpn.canSwitchNodes(for: profile.id) else { return }
                                onShowProfiles()
                            } label: {
                                HStack(spacing: 6) {
                                    Text(profile.name)
                                        .fontWeight(.medium)
                                        .foregroundStyle(.primary)
                                    Text("·")
                                        .foregroundStyle(.tertiary)
                                    Text(currentStrategyText(profile))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let node = profile.selectedNode {
                                        LatencyBadge(state: vpn.latencyState(for: node.name, profileID: profile.id))
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .font(.callout)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("current-node")
                            .contextMenu { currentNodeLatencyAction(profile) }
                        } else {
                            Text("导入并选择一个配置后即可建立 VPN 连接")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 10) {
                        if let preparation = vpn.preparingGeodata {
                            Button("取消准备") { preparation.cancel() }
                                .controlSize(.regular)
                        }
                        if connectionProgress != nil {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Toggle(isOn: connectionBinding) {
                            Text(vpn.isActive ? "已开启" : "未开启")
                        }
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.large)
                        .disabled(connectToggleDisabled)
                        .accessibilityLabel(VPNStatusText.status(vpn))
                        .accessibilityIdentifier("connect-vpn")
                    }
                }

                Divider()

                HStack(spacing: 12) {
                    proxyModeToggleTile(
                        title: "TUN 模式",
                        subtitle: vpn.isActive && vpn.tunEnabled
                            ? "虚拟网卡已接管系统流量"
                            : "通过虚拟网卡接管全部流量",
                        symbol: "network.badge.shield.half.filled",
                        tint: .blue,
                        isOn: tunBinding,
                        identifier: "toggle-tun"
                    )
                    proxyModeToggleTile(
                        title: "系统代理",
                        subtitle: vpn.systemProxyApplied
                            ? "已指向 127.0.0.1:\(vpn.proxyPort)"
                            : "HTTP / SOCKS 代理 (:\(vpn.proxyPort))",
                        symbol: "globe",
                        tint: .teal,
                        isOn: systemProxyBinding,
                        identifier: "toggle-system-proxy"
                    )
                }

                Divider()

                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("分流模式", selection: modeBinding) {
                            ForEach(TrafficMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .disabled(vpn.busy || vpn.switchingProfile)
                        .accessibilityIdentifier("mode-picker")

                        Text(vpn.library.trafficMode.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if vpn.isActive {
                        HStack(spacing: 8) {
                            Label(
                                vpn.network.memoryFootprint.map { VPNStatusText.bytes($0) } ?? "—",
                                systemImage: "memorychip"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help("Clash 内核当前内存占用")

                            Button {
                                vpn.freeTunnelMemory()
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .disabled(vpn.status != .connected)
                            .help("释放内核内存")
                            .accessibilityLabel("释放内存")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MacSurface.subtleFill, in: Capsule())
                    }
                }
            }
        }
    }

    // MARK: - Profiles Card

    private var profilesCard: some View {
        MacCard {
            VStack(alignment: .leading, spacing: 12) {
                MacSectionHeader("配置", subtitle: vpn.library.profiles.isEmpty ? nil : "共 \(vpn.library.profiles.count) 个配置") {
                    HStack(spacing: 8) {
                        if !vpn.library.profiles.isEmpty {
                            Button {
                                Task { await vpn.updateAll() }
                            } label: {
                                if vpn.updatingProfileID != nil {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                            }
                            .buttonStyle(.borderless)
                            .help("更新全部订阅")
                            .accessibilityLabel("全部更新")
                            .accessibilityIdentifier("update-all")
                            .disabled(
                                vpn.busy || vpn.switchingProfile
                                    || !vpn.library.profiles.contains { $0.sourceURL != nil }
                            )

                            Button("节点与管理") {
                                onShowProfiles()
                            }
                            .buttonStyle(.link)
                            .font(.callout)
                        }
                    }
                }

                if vpn.library.profiles.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("尚未导入任何配置。支持从订阅链接、本地文件或剪贴板导入。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button("从 URL 导入", systemImage: "link", action: onImportURL)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.regular)
                            Button("从文件导入", systemImage: "document.badge.plus", action: onImportFile)
                                .controlSize(.regular)
                        }
                    }
                    .padding(.vertical, 6)
                } else {
                    VStack(spacing: 4) {
                        ForEach(vpn.library.profiles) { profile in
                            profileRow(profile)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func profileRow(_ profile: Profile) -> some View {
        let selected = vpn.library.selectedProfileID == profile.id
        return Button {
            vpn.select(profileID: profile.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .font(.body)

                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name)
                        .font(.body.weight(selected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(vpn.updatingProfileID == profile.id ? "正在更新…" : profileSubtitle(profile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if vpn.updatingProfileID == profile.id {
                    ProgressView().controlSize(.small)
                } else if let node = profile.selectedNode,
                          let delay = vpn.latencyValue(for: node.name, profileID: profile.id) {
                    Text("\(delay) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(delayColor(delay))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .macHoverRow(selected: selected)
        .disabled(!vpn.canSelectProfile)
        .accessibilityIdentifier("profile-\(profile.name)")
        .contextMenu {
            if profile.sourceURL != nil {
                Button {
                    Task { await vpn.update(profile) }
                } label: {
                    Label("更新订阅", systemImage: "arrow.clockwise")
                }
                .disabled(!vpn.canUpdateProfile(profile.id))
            }
            Button {
                onShowDetail(profile.id)
            } label: {
                Label("详情与编辑", systemImage: "info.circle")
            }
            ProfileShareLink(profile: profile) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                onDelete(profile)
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(!vpn.canRemoveProfile(profile.id))
        }
    }

    // MARK: - Network Detection Card

    private var networkDetectionCard: some View {
        MacCard {
            VStack(alignment: .leading, spacing: 12) {
                MacSectionHeader("网络检测", subtitle: vpn.isActive ? "经当前 VPN 路由检测" : "当前本地网络出口") {
                    Button {
                        refreshNetworkDetection()
                    } label: {
                        if isRefreshingNetworkDetection {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("重新检测出口 IP 与服务状态")
                    .disabled(isRefreshingNetworkDetection || vpn.routeChangesInFlight > 0)
                    .accessibilityLabel("重新检测网络与服务状态")
                    .accessibilityIdentifier("refresh-network-detection")
                }

                if let report = detection.report {
                    Button {
                        showingOutboundIP = true
                    } label: {
                        detectionRow(report)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .macHoverRow()
                    .accessibilityIdentifier("network-detection")

                    if let failure = detection.failure {
                        Text("上次检测失败：\(failure.localizedDescription)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else if let failure = detection.failure {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("出口检测失败", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.callout)
                        Text(failure.localizedDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("重新检测") { detection.refresh() }
                            .controlSize(.small)
                            .disabled(detection.isChecking || vpn.routeChangesInFlight > 0)
                    }
                    .padding(.vertical, 4)
                } else {
                    HStack(spacing: 8) {
                        if detection.isChecking {
                            ProgressView().controlSize(.mini)
                        }
                        Text(detection.isChecking ? "正在检测出口 IP…" : "尚未检测")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Divider()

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
                            .font(.title3)
                            .foregroundStyle(riskColor(assessment.level))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AI 封号风险与调优")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(
                                assessment.actionableRemediations.isEmpty
                                    ? "查看 Claude / ChatGPT 探测与双栈检测"
                                    : "可优化 \(assessment.actionableRemediations.count) 项防风控配置"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        MacPillBadge(text: assessment.level.title, color: riskColor(assessment.level))
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .macHoverRow()
                .accessibilityIdentifier("ban-risk-audit")

                Divider()

                DisclosureGroup(isExpanded: $showingServiceStatus) {
                    VStack(spacing: 6) {
                        ForEach(ServiceTarget.allCases) { target in
                            HStack {
                                Text(target.displayName)
                                    .font(.callout)
                                Spacer()
                                if let result = services.results[target] {
                                    Text(serviceDescription(result))
                                        .font(.caption)
                                        .foregroundStyle(
                                            result.status == .restricted || result.status == .challenged
                                                ? .orange : .secondary
                                        )
                                } else {
                                    Text(services.isChecking ? "检测中…" : "未检测")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    HStack {
                        Text("服务可用性")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        if services.isChecking {
                            ProgressView().controlSize(.mini)
                        }
                        Text(serviceSummaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("service-status")
                Spacer(minLength: 0)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Recovery Banner

    private func recoveryBanner(_ issue: PrototypeVPN.Issue) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(issueTitle(issue))
                    .font(.callout.weight(.medium))
                if let message = vpn.message, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            recoveryAction(issue)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: MacSurface.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MacSurface.cardRadius, style: .continuous)
                .strokeBorder(.orange.opacity(0.28), lineWidth: 1)
        }
    }

    private func issueTitle(_ issue: PrototypeVPN.Issue) -> String {
        switch issue {
        case .permission: "需要授权网络扩展或 VPN 配置"
        case .configuration: "当前配置需要检查"
        case .remote: "无法连接到远端节点"
        case .storage: "存储异常"
        }
    }

    @ViewBuilder private func recoveryAction(_ issue: PrototypeVPN.Issue) -> some View {
        switch issue {
        case .permission:
            Button("打开系统设置", systemImage: "gearshape") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension") {
                    openURL(url)
                }
            }
            .controlSize(.small)
        case .configuration:
            Button("前往配置", systemImage: "folder") { onShowProfiles() }
                .controlSize(.small)
        case .remote:
            Button("重试连接", systemImage: "arrow.clockwise") {
                Task { await vpn.connect() }
            }
            .controlSize(.small)
            .disabled(vpn.busy || vpn.isActive)
        case .storage:
            EmptyView()
        }
    }

    // MARK: - Toolbar Menu

    private var addProfileMenu: some View {
        Menu {
            Button { onImportFile() } label: {
                Label("从文件导入", systemImage: "document.badge.plus")
            }
            Button { onPaste() } label: {
                Label("粘贴配置", systemImage: "clipboard")
            }
            Button { onImportURL() } label: {
                Label("从 URL 导入", systemImage: "link")
            }
        } label: {
            Label("添加配置", systemImage: "plus")
        }
        .accessibilityLabel("添加配置")
        .accessibilityIdentifier("add-profile")
        .disabled(vpn.busy || vpn.switchingProfile)
    }

    // MARK: - Helpers

    private var statusColor: Color {
        if vpn.status == .connected { return .green }
        if connectionProgress != nil { return .orange }
        return .secondary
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

    private var tunBinding: Binding<Bool> {
        Binding(
            get: { vpn.tunEnabled },
            set: { enabled in
                Task { await vpn.setTunEnabled(enabled) }
            }
        )
    }

    private var systemProxyBinding: Binding<Bool> {
        Binding(
            get: { vpn.systemProxyEnabled },
            set: { enabled in
                Task { await vpn.setSystemProxyEnabled(enabled) }
            }
        )
    }

    private func proxyModeToggleTile(
        title: String,
        subtitle: String,
        symbol: String,
        tint: Color,
        isOn: Binding<Bool>,
        identifier: String
    ) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((isOn.wrappedValue ? tint : Color.secondary).opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isOn.wrappedValue ? tint : Color.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .disabled(vpn.busy || vpn.switchingProfile)
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MacSurface.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isOn.wrappedValue ? tint.opacity(0.32) : Color.clear, lineWidth: 1)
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

    private func profileSubtitle(_ profile: Profile) -> String {
        var parts: [String] = []
        if let name = profile.selectedOutboundName { parts.append(name) }
        if let host = profile.sourceURL?.host() { parts.append(host) }
        else { parts.append("本地配置") }
        if let updated = profile.subscription?.lastUpdated {
            parts.append("更新于 \(updated.formatted(date: .abbreviated, time: .shortened))")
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

    private func detectionRow(_ report: OutboundIPReport) -> some View {
        HStack(spacing: 12) {
            Text(report.countryCode ?? "—")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 26)
                .background(MacSurface.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel(report.countryName.isEmpty ? "未知地区" : report.countryName)
            VStack(alignment: .leading, spacing: 2) {
                Text(hideOutboundIP ? "••••••••" : report.ip)
                    .font(.callout.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detectionSubtitle(report))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text("质量 \(report.quality.title)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(detectionColor(report.quality))
                Text(report.kind.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func detectionSubtitle(_ report: OutboundIPReport) -> String {
        var parts: [String] = []
        if !report.countryName.isEmpty { parts.append(report.countryName) }
        if let organization = report.organization, !organization.isEmpty { parts.append(organization) }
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
            overrides: vpn.library.overrides ?? .empty,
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
        if services.results.isEmpty { return "未检测" }
        let reachable = services.results.values.filter { $0.status == .reachable }.count
        return "\(reachable)/\(total) 可连接"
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
}
