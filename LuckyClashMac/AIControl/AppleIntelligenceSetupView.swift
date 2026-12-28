import SwiftUI

struct AppleIntelligenceSetupView: View {
    let vpn: PrototypeVPN

    @State private var selectedNode = ""
    @State private var saving = false
    @State private var needsReconnect = false
    @State private var errorMessage: String?

    private var profile: Profile? { vpn.library.selectedProfile }

    var body: some View {
        PlatformGroupedContent {
            Section {
                if let profile, profile.resolvedEngine == .clash {
                    LabeledContent("当前配置", value: profile.name)
                    if vpn.library.trafficMode == .rule {
                        routingControls(for: profile)
                    } else {
                        Text("请先切换到规则模式，再配置 ChatGPT 分流。")
                    }
                } else {
                    Text("请先选择一个 Clash 配置。")
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            } header: {
                Text("ChatGPT / OpenAI 分流")
            } footer: {
                Text("应用后会锁定所选节点，加固 DNS、启用流量嗅探并阻断 QUIC。隧道将仅使用 IPv4，影响所有配置。此操作不会开启 MitM 或改变设备的 Apple Intelligence 使用资格。")
            }

            Section {
                NavigationLink {
                    MitMCertificateWizardView(vpn: vpn)
                } label: {
                    LabeledContent("CA 证书", value: vpn.mitm.caTrustStatus.title)
                }
                LabeledContent("已启用模块", value: "\(vpn.mitm.modules.filter(\.enabled).count) 个")
                NavigationLink {
                    MitMScriptEditorAndLogsView(vpn: vpn)
                } label: {
                    LabeledContent("脚本执行日志", value: "\(vpn.mitm.scriptLogs.count) 条")
                }
            } header: {
                Text("证书与脚本（可选）")
            } footer: {
                Text("仅配置分流无需安装证书。\(PinningGuard.applePinnedProtectionHosts.count) 个受保护的 Apple 域名始终跳过解密。")
            }
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("Apple Intelligence 与 ChatGPT")
        .platformInlineTitle()
        .onAppear { vpn.mitm.refreshCAStatus() }
        .onChange(of: profile?.id) { _, _ in
            selectedNode = ""
            errorMessage = nil
        }
        .onChange(of: vpn.isActive) { _, active in
            if !active { needsReconnect = false }
        }
    }

    @ViewBuilder
    private func routingControls(for profile: Profile) -> some View {
        let nodes = AntiBanTuning.staticNodeNames(for: profile)
        let overrides = profile.overrides ?? .empty
        let current = AntiBanTuning.readState(overrides: overrides, tunnel: .current())
        let pinned = current.pinnedNodes[.chatGPT]
        let ready = pinned.map(nodes.contains) == true && current.hardenDNS && current.blockIPv6Leak
            && current.enableSniffer && current.blockQUIC
        LabeledContent("当前锁定", value: pinned ?? "跟随默认分流")
        if nodes.isEmpty {
            Text("当前配置没有可用的静态节点。")
        } else {
            Picker("目标节点", selection: $selectedNode) {
                Text("请选择节点").tag("")
                ForEach(nodes, id: \.self) { node in
                    Text(node).tag(node)
                }
            }
            .disabled(saving)
            if ready && (selectedNode.isEmpty || selectedNode == pinned) {
                Label("分流与防泄漏设置已保存", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button(saving ? "正在保存…" : "应用 ChatGPT 分流与防泄漏设置") {
                    applyPreset(to: profile, current: current)
                }
                .disabled(!nodes.contains(selectedNode) || saving || !vpn.canUpdateProfile(profile.id)
                          || vpn.tuningTrial.running || vpn.routeChangesInFlight > 0)
            }
        }
        if needsReconnect {
            Text("请重新连接 VPN 以使 IPv4 设置生效。")
                .foregroundStyle(.orange)
        }
    }

    private func applyPreset(to profile: Profile, current: AntiBanTuningState) {
        guard let next = AntiBanTuning.chatGPTPreset(from: current, node: selectedNode, profile: profile) else { return }
        errorMessage = nil
        saving = true
        Task {
            defer { saving = false }
            guard let latest = vpn.library.selectedProfile, latest.id == profile.id,
                  latest.overrides == profile.overrides, latest.clashRevision == profile.clashRevision,
                  vpn.library.trafficMode == .rule, !vpn.tuningTrial.running else {
                errorMessage = "配置已变化，请重新选择节点。"
                return
            }
            do {
                vpn.tuningTrial.clearResult()
                try await vpn.saveOverrides(AntiBanTuning.apply(next, to: latest.overrides ?? .empty), profileID: latest.id)
                let changed = AntiBanTuning.applyTunnelOptions(next)
                needsReconnect = vpn.isActive && (needsReconnect || changed)
                selectedNode = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
