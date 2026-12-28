#if !os(macOS)
import SwiftUI
import UIKit

@main
struct LuckyClashApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var appDelegate
    @MainActor static let vpn = PrototypeVPN()
    @MainActor static let aiControl = AIControlService(vpn: vpn)
    @AppStorage(AppAppearance.modeKey) private var appearance = "system"
    @AppStorage(AppAppearance.accentKey) private var accentHex = AppAppearance.defaultAccent

    var body: some Scene {
        WindowGroup {
            ContentView(vpn: Self.vpn)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .preferredColorScheme(AppAppearance.colorScheme(appearance))
                .tint(AppAppearance.accent(accentHex))
        }
    }
}

@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await LuckyClashApp.vpn.cloudSync.handleRemoteNotification(userInfo)
        return .newData
    }
}

#endif
