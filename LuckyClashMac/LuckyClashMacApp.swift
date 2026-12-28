import NetworkExtension
import AppKit
import SwiftUI

@main
struct LuckyClashMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate
    @State private var services = AppServices()
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppAppearance.accentKey) private var accent = AppAppearance.defaultAccent

    var body: some Scene {
        Window("LuckyClash", id: "main") {
            MacContentView(services: services)
                .frame(minWidth: 880, minHeight: 600)
                .modifier(MacAppearance())
                .tint(AppAppearance.accent(accent))
                .task {
                    delegate.services = services
                    delegate.openMainWindow = { openMainWindow() }
                    await services.start()
                }
        }
        .defaultSize(width: 1040, height: 720)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("导入配置…") {
                    openMainWindow()
                    Task { @MainActor in
                        await Task.yield()
                        NotificationCenter.default.post(name: .importLuckyClashFile, object: nil)
                    }
                }.keyboardShortcut("o")
                Button("显示主窗口") { openMainWindow() }
            }
            CommandMenu("前往") {
                ForEach(Array(MacContentView.Page.allCases.enumerated()), id: \.element.id) { index, page in
                    Button(page.title) {
                        openMainWindow()
                        NotificationCenter.default.post(name: .selectLuckyClashPage, object: page.rawValue)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            CommandMenu("VPN") {
                Button(services.vpn.isActive ? "断开 VPN" : "连接 VPN") { toggleVPN() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(services.vpn.busy || services.vpn.switchingProfile || services.vpn.library.selectedProfile == nil)
                Divider()
                Toggle("TUN 模式", isOn: Binding(
                    get: { services.vpn.tunEnabled },
                    set: { enabled in Task { await services.vpn.setTunEnabled(enabled) } }
                ))
                .disabled(services.vpn.busy || services.vpn.switchingProfile)
                Toggle("系统代理", isOn: Binding(
                    get: { services.vpn.systemProxyEnabled },
                    set: { enabled in Task { await services.vpn.setSystemProxyEnabled(enabled) } }
                ))
                .disabled(services.vpn.busy || services.vpn.switchingProfile)
                Divider()
                Picker("分流模式", selection: Binding(
                    get: { services.vpn.library.trafficMode },
                    set: { services.vpn.setMode($0) }
                )) {
                    ForEach(TrafficMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .disabled(services.vpn.busy || services.vpn.switchingProfile)
            }
        }
        Settings {
            SettingsPage(vpn: services.vpn, onShowProfile: { _ in openMainWindow() })
                .frame(minWidth: 620, idealWidth: 720, minHeight: 520, idealHeight: 640)
                .modifier(MacAppearance())
                .tint(AppAppearance.accent(accent))
        }
        MenuBarExtra {
            let statusLine = VPNStatusText.status(services.vpn)
            let profileLine = services.vpn.library.selectedProfile?.name ?? "尚未选择配置"
            Text("\(statusLine) · \(profileLine)")
            if let node = services.vpn.library.selectedProfile?.selectedOutboundName {
                Text("当前节点：\(node)")
            }
            Divider()
            Button(services.vpn.isActive ? "断开连接" : "连接") { toggleVPN() }
                .disabled(services.vpn.busy || services.vpn.switchingProfile || services.vpn.library.selectedProfile == nil)
            Divider()
            Button {
                Task { await services.vpn.setTunEnabled(!services.vpn.tunEnabled) }
            } label: {
                if services.vpn.tunEnabled {
                    Label("TUN 模式", systemImage: "checkmark")
                } else {
                    Text("TUN 模式")
                }
            }
            .disabled(services.vpn.busy || services.vpn.switchingProfile)
            Button {
                Task { await services.vpn.setSystemProxyEnabled(!services.vpn.systemProxyEnabled) }
            } label: {
                let label = services.vpn.systemProxyApplied
                    ? "系统代理 (:\(services.vpn.proxyPort))"
                    : "系统代理"
                if services.vpn.systemProxyEnabled {
                    Label(label, systemImage: "checkmark")
                } else {
                    Text(label)
                }
            }
            .disabled(services.vpn.busy || services.vpn.switchingProfile)
            Divider()
            Menu("分流模式：\(services.vpn.library.trafficMode.title)") {
                ForEach(TrafficMode.allCases, id: \.self) { mode in
                    Button {
                        services.vpn.setMode(mode)
                    } label: {
                        if services.vpn.library.trafficMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            }
            .disabled(services.vpn.busy || services.vpn.switchingProfile)
            if !services.vpn.library.profiles.isEmpty {
                Menu("切换配置") {
                    ForEach(services.vpn.library.profiles) { profile in
                        Button {
                            services.vpn.select(profileID: profile.id)
                        } label: {
                            if services.vpn.library.selectedProfileID == profile.id {
                                Label(profile.name, systemImage: "checkmark")
                            } else {
                                Text(profile.name)
                            }
                        }
                    }
                }
                .disabled(!services.vpn.canSelectProfile)
            }
            Divider()
            Button("打开主窗口") { openMainWindow() }
            SettingsLink { Text("设置…") }
            Divider()
            Button("退出 LuckyClash") { NSApp.terminate(nil) }
        } label: {
            MenuBarLabelView(vpn: services.vpn)
        }
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
    private func toggleVPN() {
        if services.vpn.isActive { services.vpn.disconnect() }
        else {
            // The connection page owns the first-use disclosure.
            if UserDefaults.standard.integer(forKey: "tunnelDisclosureVersion") != 1 { openMainWindow() }
            else { Task { await services.vpn.connect() } }
        }
    }
}

/// Renders the macOS menu bar icon and optional real-time speed indicator.
/// Acquires the `"menubar"` traffic consumer only when speed display is enabled,
/// and falls back to the plain icon immediately when disconnected.
private struct MenuBarLabelView: View {
    let vpn: PrototypeVPN
    @AppStorage(MenuBarSpeedPreferences.showSpeedKey) private var showSpeed = MenuBarSpeedPreferences.defaultShowSpeed
    @AppStorage(MenuBarSpeedPreferences.styleKey) private var speedStyleRaw = MenuBarSpeedPreferences.defaultStyle

    private var style: MenuBarSpeedStyle {
        MenuBarSpeedStyle(rawValue: speedStyleRaw) ?? .stacked
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: vpn.status == .connected ? "bolt.shield.fill" : "bolt.shield")
            if showSpeed && vpn.status == .connected {
                switch style {
                case .stacked:
                    Image(nsImage: MenuBarSpeedRenderer.shared.stackedImage(
                        upload: vpn.network.uploadRate,
                        download: vpn.network.downloadRate
                    ))
                case .inline:
                    Text(MenuBarSpeedFormatter.inlineText(
                        upload: vpn.network.uploadRate,
                        download: vpn.network.downloadRate
                    ))
                    .monospacedDigit()
                }
            }
        }
        .onChange(of: showSpeed, initial: true) { _, enabled in
            vpn.setTrafficMonitorEnabled(owner: "menubar", enabled: enabled)
        }
    }
}

/// AppKit owns the Mac appearance, including the SwiftUI hosting windows.
/// Avoid preferredColorScheme here: its window override can survive a return to nil.
private struct MacAppearance: ViewModifier {
    @AppStorage(AppAppearance.modeKey) private var mode = "system"

    func body(content: Content) -> some View {
        content
            .onChange(of: mode, initial: true) { _, mode in
                switch mode {
                case "light": NSApp.appearance = NSAppearance(named: .aqua)
                case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                default: NSApp.appearance = nil
                }
            }
    }
}
