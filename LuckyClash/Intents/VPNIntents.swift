import AppIntents
import Foundation
import NetworkExtension

private enum IntentFailure: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let value): value }
    }
}

private enum IntentControl {
    @MainActor static func service() async throws -> AIControlService {
        #if os(macOS)
        guard let services = AppServices.current else {
            throw IntentFailure.message("LuckyClash 正在初始化，请打开应用后重试。")
        }
        await services.vpn.refresh()
        return services.aiControl
        #else
        await LuckyClashApp.vpn.refresh()
        return LuckyClashApp.aiControl
        #endif
    }

    @MainActor static func run(tool: String, arguments: [String: AIJSONValue] = [:]) async throws -> AIJSONValue {
        let control = try await service()
        let response = await control.execute(AIControlRequest(
            tool: tool,
            arguments: arguments,
            source: .intent,
            clientInfo: "AppIntents"
        ))
        guard response.ok else {
            throw IntentFailure.message(response.error ?? "操作未能完成。")
        }
        return response.data ?? .null
    }
}

struct GetVPNStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "查询 LuckyClash 状态"
    static let description = IntentDescription("查询当前 VPN 连接状态、分流模式与活动配置。")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let data = try await IntentControl.run(tool: "get_vpn_status")
        let status = data.objectValue?["status"]?.stringValue ?? "unknown"
        let mode = data.objectValue?["mode"]?.stringValue ?? "rule"
        let profileName = data.objectValue?["activeProfile"]?.objectValue?["name"]?.stringValue ?? "未选择配置"
        return .result(value: "状态：\(status)，模式：\(mode)，配置：\(profileName)")
    }
}

struct ConnectVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "连接 LuckyClash"
    static let description = IntentDescription("使用当前选择的配置连接 VPN。")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        guard UserDefaults.standard.integer(forKey: "tunnelDisclosureVersion") == 1 else {
            throw IntentFailure.message("请先在 LuckyClash 中查看并同意 VPN 数据使用说明。")
        }
        _ = try await IntentControl.run(tool: "connect_vpn")
        return .result()
    }
}

struct DisconnectVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "断开 LuckyClash"
    static let description = IntentDescription("断开当前 VPN 连接。")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        _ = try await IntentControl.run(tool: "disconnect_vpn")
        return .result()
    }
}

enum IntentTrafficMode: String, AppEnum {
    case rule, global, direct
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "分流模式"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .rule: "规则", .global: "全局", .direct: "直连"
    ]
}

struct SetVPNModeIntent: AppIntent {
    static let title: LocalizedStringResource = "切换 LuckyClash 分流模式"
    static let openAppWhenRun = true
    @Parameter(title: "模式") var mode: IntentTrafficMode

    @MainActor func perform() async throws -> some IntentResult {
        _ = try await IntentControl.run(tool: "set_traffic_mode", arguments: [
            "mode": .string(mode.rawValue)
        ])
        return .result()
    }
}

struct SelectVPNGroupIntent: AppIntent {
    static let title: LocalizedStringResource = "选择 LuckyClash 策略组节点"
    static let openAppWhenRun = true
    @Parameter(title: "策略组名称") var group: String
    @Parameter(title: "成员名称") var member: String

    @MainActor func perform() async throws -> some IntentResult {
        _ = try await IntentControl.run(tool: "select_group_member", arguments: [
            "group": .string(group),
            "member": .string(member)
        ])
        return .result()
    }
}

struct LuckyClashShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConnectVPNIntent(), phrases: ["用 \(.applicationName) 连接 VPN"], shortTitle: "连接 VPN", systemImageName: "bolt.shield")
        AppShortcut(intent: DisconnectVPNIntent(), phrases: ["用 \(.applicationName) 断开 VPN"], shortTitle: "断开 VPN", systemImageName: "bolt.slash")
        AppShortcut(intent: GetVPNStatusIntent(), phrases: ["查询 \(.applicationName) 状态"], shortTitle: "查询状态", systemImageName: "info.circle")
    }
}
