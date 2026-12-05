#if !os(macOS)
import AppIntents
import Foundation

@available(iOS 18.0, *)
struct SetVPNControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "设置 VPN 连接"
    static let openAppWhenRun = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    @Parameter(title: "连接") var value: Bool

    init() {}

    init(value: Bool) {
        self.value = value
    }

    @MainActor func perform() async throws -> some IntentResult {
        #if LUCKYCLASH_APP
        if value {
            _ = try await ConnectVPNIntent().perform()
        } else {
            _ = try await DisconnectVPNIntent().perform()
        }
        #else
        try ControlIntentError.requireApp()
        #endif
        return .result()
    }
}

#if LUCKYCLASH_APP
// VPN operations use the app's controller and profile library. Run them in
// the app process without bringing its interface to the foreground.
@available(iOS 18.0, *)
extension SetVPNControlIntent: ForegroundContinuableIntent {}
#endif

private enum ControlIntentError: LocalizedError {
    case appRequired
    var errorDescription: String? { "请打开 LuckyClash 后重试。" }
    static func requireApp() throws { throw ControlIntentError.appRequired }
}

#endif
