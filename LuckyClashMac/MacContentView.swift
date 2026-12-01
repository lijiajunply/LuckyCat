import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

struct MacContentView: View {
    enum Page: Hashable { case connection, network, profiles, settings }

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
            List(selection: $page) {
                Label("连接", systemImage: "bolt.shield").tag(Page.connection).accessibilityIdentifier("mac-page-connection")
                Label("配置", systemImage: "folder").tag(Page.profiles).accessibilityIdentifier("mac-page-profiles")
                Label("网络", systemImage: "waveform.path.ecg").tag(Page.network).accessibilityIdentifier("mac-page-network")
                Label("设置", systemImage: "gearshape").tag(Page.settings).accessibilityIdentifier("mac-page-settings")
            }
            .listStyle(.sidebar)
            .font(.platformBody)
            .environment(\.defaultMinListRowHeight, 42)
            .navigationTitle("LuckyClash")
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 280)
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
                    MacProfilesView(vpn: vpn)
                case .network:
                    MacNetworkView(vpn: vpn)
                case .settings:
                    SettingsPage(vpn: vpn, onShowProfile: { detailProfileID = $0 })
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .font(.platformBody)
        .controlSize(.large)
        .environment(\.defaultMinListRowHeight, 40)
        .toast(vpn.toast, enabled: detailProfileID == nil && !showingInfo)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.yaml, .json, .plainText]) { result in
            switch result {
            case .success(let url):
                vpn.importFile(url)
                showingPreview = vpn.hasStagedImport
                if !showingPreview, let error = vpn.importError {
                    vpn.showToast(error)
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    vpn.showToast("无法打开配置文件。")
                }
            }
        }
        .sheet(isPresented: $showingPaste, onDismiss: presentStagedPreview) {
            PasteConfiguration(name: $pendingImportName) { text in
                vpn.stage(Data(text.utf8))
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
