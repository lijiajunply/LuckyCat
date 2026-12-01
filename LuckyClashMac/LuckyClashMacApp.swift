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
                .frame(minWidth: 900, minHeight: 640)
                .modifier(MacAppearance())
                .tint(AppAppearance.accent(accent))
                .task {
                    delegate.services = services
                    await services.start()
                }
        }
        .defaultSize(width: 980, height: 720)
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
            CommandMenu("VPN") {
                Button(services.vpn.isActive ? "断开" : "连接") { toggleVPN() }
                    .disabled(services.vpn.busy || services.vpn.switchingProfile || services.vpn.library.selectedProfile == nil)
            }
        }
        Settings {
            SettingsPage(vpn: services.vpn, onShowProfile: { _ in openMainWindow() })
                .font(.platformBody)
                .controlSize(.regular)
                .environment(\.defaultMinListRowHeight, 36)
                .frame(width: 720, height: 650)
                .modifier(MacAppearance())
                .tint(AppAppearance.accent(accent))
        }
        MenuBarExtra("LuckyClash", systemImage: services.vpn.status == .connected ? "bolt.shield.fill" : "bolt.shield") {
            Text(VPNStatusText.status(services.vpn))
            Text(services.vpn.library.selectedProfile?.name ?? "尚未选择配置")
            if let node = services.vpn.library.selectedProfile?.globalTarget { Text(node) }
            Divider()
            Button(services.vpn.isActive ? "断开 VPN" : "连接 VPN") { toggleVPN() }
                .disabled(services.vpn.busy || services.vpn.switchingProfile || services.vpn.library.selectedProfile == nil)
            Button("打开主窗口") { openMainWindow() }
            SettingsLink { Text("设置…") }
            Divider()
            Button("退出 LuckyClash") { NSApp.terminate(nil) }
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
