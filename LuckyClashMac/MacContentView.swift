import AppKit
import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

struct MacContentView: View {
    enum Page: String, Hashable, CaseIterable, Identifiable {
        case connection, profiles, network, settings, appearance, subscriptions, resources, advanced, overrides, aiControl, diagnostics

        var id: Self { self }
        var title: String {
            switch self {
            case .connection: "连接"
            case .profiles: "配置"
            case .network: "网络"
            case .settings: "通用"
            case .appearance: "外观"
            case .subscriptions: "订阅管理"
            case .resources: "资源管理"
            case .advanced: "高级网络"
            case .overrides: "全局覆写"
            case .aiControl: "AI 调控"
            case .diagnostics: "本地诊断"
            }
        }
        var symbol: String {
            switch self {
            case .connection: "bolt.shield.fill"
            case .profiles: "folder.fill"
            case .network: "waveform.path.ecg"
            case .settings: "gearshape"
            case .appearance: "paintpalette.fill"
            case .subscriptions: "arrow.triangle.2.circlepath"
            case .resources: "externaldrive.fill"
            case .advanced: "network"
            case .overrides: "slider.horizontal.3"
            case .aiControl: "sparkles"
            case .diagnostics: "stethoscope"
            }
        }
        var color: Color {
            switch self {
            case .connection: .green
            case .profiles: .blue
            case .network: .purple
            case .settings: .gray
            case .appearance: .indigo
            case .subscriptions: .orange
            case .resources: .brown
            case .advanced: .blue
            case .overrides: .gray
            case .aiControl: .teal
            case .diagnostics: .pink
            }
        }
    }

    let services: AppServices
    @State private var vpn: PrototypeVPN
    @State private var page: Page
    @State private var sidebarSearch = ""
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
                if services.systemExtension.state != .ready {
                    HStack {
                        Image(systemName: "network.badge.shield.half.filled")
                        Text(services.systemExtension.state.message).font(.platformCallout)
                        Spacer()
                        if services.systemExtension.state == .activating || services.systemExtension.state == .awaitingApproval {
                            Button("取消等待") { services.systemExtension.cancelWaiting() }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(.background)
                    Divider()
                }
                switch page {
                case .connection:
                    ConnectionPage(vpn: vpn,
                        onImportFile: { showingImporter = true },
                        onPaste: { showingPaste = true },
                        onImportURL: { vpn.discardImport(); showingURLImport = true },
                        onImportQR: {},
                        onShowDetail: { detailProfileID = $0 },
                        onDelete: { pendingDeletion = $0 },
                        onShowProfiles: { page = .profiles })
                case .profiles:
                    MacProfilesView(vpn: vpn,
                        onImportFile: { showingImporter = true },
                        onPaste: { showingPaste = true },
                        onImportURL: { vpn.discardImport(); showingURLImport = true },
                        onShowConnection: { page = .connection },
                        onShowInfo: { showingInfo = true })
                case .network:
                    MacNetworkView(vpn: vpn)
                case .settings:
                    SettingsPage(vpn: vpn, onShowProfile: { detailProfileID = $0 })
                default:
                    NavigationStack {
                        settingsDestination
                    }
                    .id(page)
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            if #available(macOS 26, *) {
                DefaultToolbarItem(kind: .sidebarToggle, placement: .navigation)
                    .sharedBackgroundVisibility(.hidden)
            }
        }
        .font(.platformBody)
        .controlSize(.regular)
        .environment(\.defaultMinListRowHeight, 36)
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
            }.frame(minWidth: 600, minHeight: 430)
        }
        .sheet(isPresented: $showingURLImport, onDismiss: presentStagedPreview) {
            URLImport(vpn: vpn, name: $pendingImportName).frame(minWidth: 560, minHeight: 360)
        }
        .sheet(isPresented: $showingPreview, onDismiss: vpn.discardImport) {
            if let first = vpn.imported.first {
                ImportPreview(vpn: vpn, selectedNode: first.id, initialName: pendingImportName).frame(minWidth: 600, minHeight: 500)
            } else {
                ImportPreview(vpn: vpn, selectedNode: "", initialName: pendingImportName).frame(minWidth: 600, minHeight: 500)
            }
        }
        .sheet(isPresented: Binding(
            get: { detailProfileID != nil },
            set: { if !$0 { detailProfileID = nil } }
        )) {
            if let detailProfileID {
                ProfileDetailView(vpn: vpn, profileID: detailProfileID)
            }
        }
        .sheet(isPresented: $showingInfo) {
            ConnectionInfoView(vpn: vpn)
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
        .onOpenURL { url in
            handleOpenURL(url)
        }
    }

    private var sidebar: some View {
        List(selection: $page) {
            if sidebarSearch.isEmpty {
                HStack(spacing: 10) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LuckyClash").font(.system(size: 16, weight: .semibold))
                        Text("网络与代理设置").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                .selectionDisabled()
            }
            sidebarSection("", pages: [.connection, .profiles, .network])
            sidebarSection("设置", pages: [.settings, .appearance, .subscriptions, .resources])
            sidebarSection("高级", pages: [.advanced, .overrides, .aiControl, .diagnostics])
        }
        .listStyle(.sidebar)
        .font(.system(size: 13))
        .environment(\.defaultMinListRowHeight, 34)
        .searchable(text: $sidebarSearch, placement: .sidebar, prompt: "搜索设置")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(vpn.status == .connected ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 3) {
                    Text(VPNStatusText.status(vpn)).font(.system(size: 12, weight: .medium))
                    Text(vpn.library.selectedProfile?.name ?? "尚未选择配置")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
        }
        .navigationTitle("LuckyClash")
        .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
    }

    @ViewBuilder private func sidebarSection(_ title: String, pages: [Page]) -> some View {
        let matches = pages.filter { sidebarSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(sidebarSearch) }
        if !matches.isEmpty {
            Section(title) {
                ForEach(matches) { item in
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 25, height: 25)
                            .background(item.color.gradient, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .padding(.vertical, 2)
                    .tag(item)
                    .accessibilityIdentifier("mac-page-" + item.rawValue)
                }
            }
        }
    }

    @ViewBuilder private var settingsDestination: some View {
        switch page {
        case .appearance: AppearanceSettingsView()
        case .subscriptions: SubscriptionManagementView(vpn: vpn, onShowDetail: { detailProfileID = $0 })
        case .resources: ResourceManagementView(vpn: vpn)
        case .advanced: AdvancedNetworkView(vpn: vpn)
        case .overrides: ConfigurationOverridesView(vpn: vpn)
        case .aiControl: MacAIControlSettingsView(services: services)
        case .diagnostics: DiagnosticsView(log: vpn.diagnostics)
        default: EmptyView()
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
