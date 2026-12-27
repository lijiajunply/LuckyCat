import AppKit
import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

struct MacContentView: View {
    enum Page: String, Hashable, CaseIterable, Identifiable {
        case connection, profiles, network, overrides, aiControl, settings

        var id: Self { self }
        var title: String {
            switch self {
            case .connection: "连接"
            case .profiles: "配置"
            case .network: "网络"
            case .overrides: "全局覆写"
            case .aiControl: "AI 调控"
            case .settings: "设置"
            }
        }
        var symbol: String {
            switch self {
            case .connection: "bolt.shield"
            case .profiles: "folder"
            case .network: "waveform.path.ecg"
            case .overrides: "slider.horizontal.3"
            case .aiControl: "sparkles"
            case .settings: "gearshape"
            }
        }
    }

    let services: AppServices
    @State private var vpn: PrototypeVPN
    @State private var page: Page
    @State private var showingImporter = false
    @State private var showingPaste = false
    @State private var showingURLImport = false
    @State private var pendingImportName = ""
    @State private var showingPreview = false
    @State private var pendingDeletion: Profile?
    @State private var detailProfileID: UUID?
    @State private var showingInfo = false

    init(services: AppServices) {
        self.services = services
        _vpn = State(initialValue: services.vpn)
        _page = State(initialValue: .connection)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                if services.systemExtension.state != .ready && services.systemExtension.state != .idle {
                    systemExtensionBanner
                    Divider()
                }
                detailContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationSplitViewStyle(.balanced)
        .toast(vpn.toast, enabled: detailProfileID == nil && !showingInfo)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.yaml, .json, .plainText]) { result in
            switch result {
            case .success(let url):
                Task {
                    await vpn.importFile(url)
                    showingPreview = vpn.hasStagedImport
                    if !showingPreview, let error = vpn.importError {
                        vpn.showToast(error)
                    }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    vpn.showToast("无法打开配置文件。")
                }
            }
        }
        .sheet(isPresented: $showingPaste, onDismiss: presentStagedPreview) {
            PasteConfiguration(name: $pendingImportName) { text in
                await vpn.stage(Data(text.utf8))
                return vpn.imported.isEmpty ? vpn.importError : nil
            }
            .frame(minWidth: 560, minHeight: 420)
        }
        .sheet(isPresented: $showingURLImport, onDismiss: presentStagedPreview) {
            URLImport(vpn: vpn, name: $pendingImportName)
                .frame(minWidth: 520, minHeight: 320)
        }
        .sheet(isPresented: $showingPreview, onDismiss: vpn.discardImport) {
            if let first = vpn.imported.first {
                ImportPreview(vpn: vpn, selectedNode: first.id, initialName: pendingImportName)
                    .frame(minWidth: 560, minHeight: 480)
            } else {
                ImportPreview(vpn: vpn, selectedNode: "", initialName: pendingImportName)
                    .frame(minWidth: 560, minHeight: 480)
            }
        }
        .sheet(isPresented: Binding(
            get: { detailProfileID != nil },
            set: { if !$0 { detailProfileID = nil } }
        )) {
            if let detailProfileID {
                ProfileDetailView(vpn: vpn, profileID: detailProfileID)
                    .frame(minWidth: 620, minHeight: 520)
            }
        }
        .sheet(isPresented: $showingInfo) {
            ConnectionInfoView(vpn: vpn)
                .frame(minWidth: 480, minHeight: 440)
        }
        .alert("删除配置？", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { profile in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { Task { await vpn.remove(profile) } }
        } message: { profile in
            Text("将从本机删除「\(profile.name)」及其节点凭据。")
        }
        .onAppear { services.windowVisibility(true) }
        .onDisappear { services.windowVisibility(false) }
        .onReceive(NotificationCenter.default.publisher(for: .importLuckyClashFile)) { _ in
            showingImporter = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectLuckyClashPage)) { notification in
            if let raw = notification.object as? String, let target = Page(rawValue: raw) {
                page = target
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
    }

    @ViewBuilder private var detailContent: some View {
        switch page {
        case .connection:
            MacConnectionView(
                vpn: vpn,
                onImportFile: { showingImporter = true },
                onPaste: { showingPaste = true },
                onImportURL: { vpn.discardImport(); showingURLImport = true },
                onShowDetail: { detailProfileID = $0 },
                onDelete: { pendingDeletion = $0 },
                onShowProfiles: { page = .profiles },
                onShowInfo: { showingInfo = true }
            )
        case .profiles:
            MacProfilesView(
                vpn: vpn,
                onImportFile: { showingImporter = true },
                onPaste: { showingPaste = true },
                onImportURL: { vpn.discardImport(); showingURLImport = true },
                onShowConnection: { page = .connection },
                onShowInfo: { showingInfo = true }
            )
        case .network:
            MacNetworkView(vpn: vpn)
        case .overrides:
            NavigationStack {
                ConfigurationOverridesView(vpn: vpn)
            }
            .id(page)
        case .aiControl:
            NavigationStack {
                MacAIControlSettingsView(services: services)
            }
            .id(page)
        case .settings:
            SettingsPage(vpn: vpn, onShowProfile: { detailProfileID = $0 })
        }
    }

    private var systemExtensionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "network.badge.shield.half.filled")
                .foregroundStyle(.orange)
            Text(services.systemExtension.state.message)
                .font(.callout)
            Spacer(minLength: 8)
            if services.systemExtension.state == .activating || services.systemExtension.state == .awaitingApproval {
                Button("取消等待") { services.systemExtension.cancelWaiting() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.08))
    }

    private var sidebar: some View {
        List(selection: $page) {
            Section {
                ForEach([Page.connection, .profiles, .network]) { item in
                    sidebarItem(item)
                }
            }
            Section("管理") {
                ForEach([Page.overrides, .aiControl, .settings]) { item in
                    sidebarItem(item)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarStatusFooter
        }
        .navigationTitle("LuckyClash")
        .navigationSplitViewColumnWidth(min: 196, ideal: 214, max: 260)
    }

    private func sidebarItem(_ item: Page) -> some View {
        Label(item.title, systemImage: item.symbol)
            .tag(item)
            .accessibilityIdentifier("mac-page-" + item.rawValue)
    }

    private var sidebarStatusFooter: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Circle()
                    .fill(sidebarStatusColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(VPNStatusText.status(vpn))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(vpn.library.selectedProfile?.name ?? "尚未选择配置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    toggleVPNFromSidebar()
                } label: {
                    Image(systemName: "power")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(vpn.isActive ? Color.accentColor : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            (vpn.isActive ? Color.accentColor.opacity(0.14) : MacSurface.subtleFill),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(vpn.busy || vpn.switchingProfile || vpn.library.selectedProfile == nil)
                .help(vpn.isActive ? "断开 VPN" : "连接 VPN")
                .accessibilityLabel(vpn.isActive ? "断开 VPN" : "连接 VPN")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var sidebarStatusColor: Color {
        if vpn.status == .connected { return .green }
        if vpn.switchingProfile || vpn.requestingConnection
            || [.connecting, .reasserting, .disconnecting].contains(vpn.status) {
            return .orange
        }
        return .secondary.opacity(0.6)
    }

    private func toggleVPNFromSidebar() {
        if vpn.isActive {
            vpn.disconnect()
        } else if UserDefaults.standard.integer(forKey: "tunnelDisclosureVersion") != 1 {
            page = .connection
        } else {
            Task { await vpn.connect() }
        }
    }

    private func handleOpenURL(_ url: URL) {
        if url == VPNWidgetStatus.connectionURL {
            page = .connection
            return
        }
        // Subscription links use clash://install-config or luckyclash://install-config.
        guard ["clash", "luckyclash"].contains(url.scheme?.lowercased() ?? "") else { return }
        let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "url" })?.value
        guard let target, RemoteImport.url(from: target) != nil else { return }
        page = .profiles
        pendingImportName = ""
        vpn.discardImport()
        Task {
            if await vpn.importURL(target) {
                showingPreview = true
            } else if let error = vpn.importError {
                vpn.showToast(error)
            }
        }
    }

    /// Opens the import preview once the source sheet has finished
    /// dismissing; presenting a second sheet during dismissal is unreliable.
    private func presentStagedPreview() {
        guard vpn.hasStagedImport else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            showingPreview = true
        }
    }
}
