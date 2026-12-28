import AppKit
import NetworkExtension
import Observation

@MainActor @Observable
final class AppServices {
    static weak var current: AppServices?
    let systemExtension: MacSystemExtensionService
    let loginItem: MacLoginItemService
    let vpn: PrototypeVPN
    let aiControl: AIControlService
    @ObservationIgnored private var aiServer: MacAIControlServer?
    private(set) var aiServerRunning = false
    private(set) var aiServerError: String?
    var aiSocketPath: String { MacAIControlAuth.defaultSocketPath }
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var subscriptionUpdateTask: Task<Void, Never>?
    private(set) var quitError: String?

    init() {
        let service = MacSystemExtensionService()
        systemExtension = service
        loginItem = MacLoginItemService()
        let vpnInstance: PrototypeVPN
        if PlatformEnvironment.isTesting {
            vpnInstance = PrototypeVPN(tunnel: PreviewTunnelController())
        } else {
            vpnInstance = PrototypeVPN(tunnel: SystemTunnelController(preparation: { try await service.activate() }))
        }
        vpn = vpnInstance
        let control = AIControlService(vpn: vpnInstance)
        control.confirmationHandler = { request in
            await MacAIConfirmationPresenter.confirm(request)
        }
        aiControl = control
        AppServices.current = self
    }

    func start() async {
        guard !started else { return }
        started = true
        if PlatformEnvironment.isTesting { await vpn.refresh(); return }
        observers.append(NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.vpn.updateStatus() }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.loginItem.refresh()
                    await self?.vpn.refresh()
                    await self?.vpn.updateDueProfiles()
                }
            })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.vpn.network.setConnectionActive(false)
                }
            })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.vpn.refresh() }
            })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in try? await self?.vpn.disconnectForTermination() }
            })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.updateWindowObservation(excluding: name == NSWindow.willCloseNotification ? event.object as? NSWindow : nil)
                }
            })
        }
        await vpn.refresh()
        await vpn.updateDueProfiles()
        syncAIControlServer()
        subscriptionUpdateTask = Task { [vpn] in
            await vpn.monitorSubscriptionUpdates()
        }
    }

    isolated deinit {
        subscriptionUpdateTask?.cancel()
        aiServer?.stop()
    }

    func syncAIControlServer() {
        guard !PlatformEnvironment.isTesting else { return }
        if aiControl.policy.isMCPEnabled {
            if aiServer == nil {
                let control = aiControl
                aiServer = MacAIControlServer(
                    socketPath: aiSocketPath,
                    tokenProvider: { MacAIControlAuth.loadOrCreateToken() },
                    listToolsHandler: { await MainActor.run { control.availableTools } },
                    executeHandler: { request in await control.execute(request) }
                )
            }
            do {
                try aiServer?.start()
                aiServerRunning = aiServer?.isRunning ?? false
                aiServerError = nil
            } catch {
                aiServerRunning = false
                aiServerError = error.localizedDescription
            }
        } else {
            aiServer?.stop()
            aiServerRunning = false
            aiServerError = nil
        }
    }

    func windowVisibility(_ visible: Bool) {
        if visible { vpn.setNetworkObservationEnabled(true) }
        else { updateWindowObservation() }
    }

    private func updateWindowObservation(excluding closing: NSWindow? = nil) {
        let visible = NSApp.windows.contains {
            $0 !== closing && $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled)
        }
        vpn.setNetworkObservationEnabled(visible)
    }

    func prepareToQuit() async -> Bool {
        aiServer?.stop()
        aiServerRunning = false
        do {
            try await vpn.disconnectForTermination()
            return true
        } catch {
            quitError = error.localizedDescription
            return false
        }
    }
}

extension Notification.Name {
    static let importLuckyClashFile = Notification.Name("LuckyClash.importFile")
    static let selectLuckyClashPage = Notification.Name("LuckyClash.selectPage")
}

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    var services: AppServices?
    var openMainWindow: (() -> Void)?
    private var terminating = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        NSApp.registerForRemoteNotifications()
        Task { @MainActor in
            await Task.yield()
            let hasVisibleMain = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
            guard !hasVisibleMain else { return }
            NSApp.activate(ignoringOtherApps: true)
            if let openMainWindow {
                openMainWindow()
                return
            }
            if let fileMenu = NSApp.mainMenu?.items.first(where: { $0.submenu?.items.contains(where: { $0.title == "显示主窗口" }) == true })?.submenu,
               let index = fileMenu.items.firstIndex(where: { $0.title == "显示主窗口" }) {
                fileMenu.performActionForItem(at: index)
            }
        }
    }
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        Task { @MainActor [weak self] in
            await self?.services?.vpn.cloudSync.handleRemoteNotification(userInfo)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openMainWindow?()
        }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating, let services else { return .terminateCancel }
        terminating = true
        Task {
            var mayQuit = await services.prepareToQuit()
            if !mayQuit {
                let alert = NSAlert()
                alert.messageText = "VPN 尚未确认断开"
                alert.informativeText = services.quitError ?? "请重试断开连接。"
                alert.addButton(withTitle: "重试")
                alert.addButton(withTitle: "取消退出")
                alert.addButton(withTitle: "仍然退出")
                switch alert.runModal() {
                case .alertFirstButtonReturn: mayQuit = await services.prepareToQuit()
                case .alertThirdButtonReturn: mayQuit = true
                default: break
                }
            }
            terminating = false
            sender.reply(toApplicationShouldTerminate: mayQuit)
        }
        return .terminateLater
    }
}

/// Used only in a Debug test process; never reads or writes system VPN preferences.
@MainActor
private final class PreviewTunnelController: TunnelController {
    func prepare() async throws { throw MacSystemExtensionService.Failure(message: "测试环境不安装网络扩展。") }
    func load() async throws -> NETunnelProviderManager? { nil }
    func save(_ manager: NETunnelProviderManager) async throws { throw ClashLiveFailure.unavailable }
    func start(_ session: NETunnelProviderSession) throws { throw ClashLiveFailure.unavailable }
    func stop(_ connection: NEVPNConnection) {}
}
