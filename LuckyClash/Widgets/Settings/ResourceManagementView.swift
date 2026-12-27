import SwiftUI

struct ResourceManagementView: View {
    let vpn: PrototypeVPN
    @AppStorage("closeConnectionsOnNodeSwitch") private var closeConnectionsOnNodeSwitch = true
    @AppStorage("latencyTestURL") private var latencyTestURL = ClashLatencyTester.defaultTestURL
    @AppStorage(ClashGeodata.geoIPSourceKey) private var geoIPSource = ""
    @AppStorage(ClashGeodata.geoSiteSourceKey) private var geoSiteSource = ""
    @AppStorage(ClashGeodata.updateIntervalKey) private var updateInterval = 0
    @State private var resources: [ClashGeodata.Status] = []

    var body: some View {
        PlatformGroupedContent {
            Section {
                Toggle("切换节点时关闭已有连接", isOn: $closeConnectionsOnNodeSwitch)

                VStack(alignment: .leading, spacing: 6) {
                    Text("延迟测试链接")
                    TextField("默认测试链接", text: $latencyTestURL)
                        .font(.subheadline)
                        .platformKeyboardType(.URL)
                        .platformAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel(Text("延迟测试链接"))
                }
            } header: {
                Text("连接与测速")
            } footer: {
                Text("策略组配置了测试链接时，优先使用策略组的链接。")
            }

            Section {
                Picker("自动更新", selection: $updateInterval) {
                    Text("仅手动").tag(0)
                    Text("每天").tag(1)
                    Text("每周").tag(7)
                    Text("每月").tag(30)
                }
                TextField("自定义 GeoIP HTTPS 地址", text: $geoIPSource)
                    .platformKeyboardType(.URL).platformAutocapitalization(.never).autocorrectionDisabled()
                TextField("自定义 GeoSite HTTPS 地址", text: $geoSiteSource)
                    .platformKeyboardType(.URL).platformAutocapitalization(.never).autocorrectionDisabled()
                ForEach(resources) { resource in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(resource.name)
                        if let size = resource.size, let modified = resource.modified {
                            Text("\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) · \(modified.formatted(date: .abbreviated, time: .shortened))\(resource.bundled == nil ? "" : " · 内置")")
                                .font(.platformFootnote).foregroundStyle(.secondary)
                        } else if let bundled = resource.bundled {
                            Text("内置 · \(bundled.formatted(date: .abbreviated, time: .shortened))")
                                .font(.platformFootnote).foregroundStyle(.secondary)
                        } else {
                            Text("尚未下载").font(.platformFootnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let update = vpn.manualGeodataUpdate {
                    ProgressView("正在更新资源…")
                    Button("取消更新", role: .cancel) { update.cancel() }
                } else {
                    Button {
                        vpn.manualGeodataUpdate = Task {
                            defer { vpn.manualGeodataUpdate = nil }
                            do {
                                var yaml = ""
                                if let profile = vpn.library.selectedProfile, profile.resolvedEngine == .clash {
                                    yaml = try await vpn.effectiveConfiguration(for: profile)
                                }
                                try await ClashGeodata.ensure(yaml: yaml, force: true)
                                vpn.showToast("资源已更新", isSuccess: true)
                            } catch is CancellationError {
                                return
                            } catch { vpn.showToast(error.localizedDescription) }
                        }
                    } label: {
                        Label("更新 Geo 资源", systemImage: "arrow.clockwise")
                    }
                    .disabled(vpn.busy || vpn.isActive)
                }
            } footer: {
                Text("App 内置 GeoIP 和 GeoSite，首次连接无需下载。自定义地址优先于配置中的地址，无法下载时先使用内置文件。到期后在后台更新，更新失败时保留旧文件。")
            }
        }
        .navigationTitle("资源管理")
        .task(id: vpn.manualGeodataUpdate != nil) { reload() }
    }

    private func reload() {
        do { resources = try ClashGeodata.status() }
        catch { vpn.showToast(error.localizedDescription) }
    }
}
