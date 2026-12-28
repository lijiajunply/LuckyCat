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
    #if os(macOS)
    @MainActor static func service() async throws -> AIControlService {
        guard let services = AppServices.current else {
            throw IntentFailure.message("LuckyClash 正在初始化，请打开应用后重试。")
        }
        await services.vpn.refresh()
        return services.aiControl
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
    #else
    @MainActor static func statusSummary() async -> String {
        let vpn = LuckyClashApp.vpn
        await vpn.refresh()
        await vpn.updateStatus()
        let status: String
        switch vpn.status {
        case .connected: status = "connected"
        case .connecting: status = "connecting"
        case .disconnecting: status = "disconnecting"
        case .reasserting: status = "reasserting"
        case .disconnected: status = "disconnected"
        case .invalid: status = "invalid"
        @unknown default: status = "unknown"
        }
        let mode = vpn.library.trafficMode.rawValue
        let profileName = vpn.library.selectedProfile?.name ?? "未选择配置"
        return "状态：\(status)，模式：\(mode)，配置：\(profileName)"
    }

    @MainActor static func connect() async throws {
        let vpn = LuckyClashApp.vpn
        await vpn.refresh()
        try await waitUntilReady(vpn)
        guard vpn.library.selectedProfile != nil else {
            throw IntentFailure.message("请先在 LuckyClash 中选择配置。")
        }
        if vpn.status != .connected {
            await vpn.connect()
            let deadline = ContinuousClock.now + .seconds(35)
            while ContinuousClock.now < deadline {
                await vpn.updateStatus()
                if vpn.status == .connected { return }
                if !vpn.isActive {
                    throw IntentFailure.message(vpn.message ?? "VPN 未能连接。")
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw IntentFailure.message(vpn.message ?? "VPN 连接超时。")
        }
    }

    @MainActor static func disconnect() async throws {
        let vpn = LuckyClashApp.vpn
        await vpn.refresh()
        try await waitUntilReady(vpn)
        if vpn.isActive {
            vpn.disconnect()
            let deadline = ContinuousClock.now + .seconds(30)
            while vpn.isActive && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(150))
                await vpn.updateStatus()
            }
            if vpn.isActive {
                throw IntentFailure.message("VPN 断开超时。")
            }
        }
    }

    @MainActor static func setMode(_ mode: TrafficMode) async throws {
        let vpn = LuckyClashApp.vpn
        await vpn.refresh()
        try await waitUntilReady(vpn)
        guard vpn.library.selectedProfile != nil else {
            throw IntentFailure.message("请先选择配置。")
        }
        vpn.setMode(mode)
        try await waitForRouteChange(vpn)
    }

    @MainActor static func selectGroupMember(group groupName: String, member: String) async throws {
        let vpn = LuckyClashApp.vpn
        await vpn.refresh()
        try await waitUntilReady(vpn)
        guard let profile = vpn.library.selectedProfile else {
            throw IntentFailure.message("当前没有选中的配置。")
        }
        guard let group = profile.clashGroups?.first(where: { $0.name == groupName }) else {
            throw IntentFailure.message("找不到策略组：\(groupName)")
        }
        guard group.isSelectable || group.canPin else {
            throw IntentFailure.message("策略组「\(groupName)」不支持手动切换。")
        }
        let members = vpn.members(for: group, profileID: profile.id)
        guard members.contains(member) else {
            throw IntentFailure.message("策略组「\(groupName)」中不存在成员「\(member)」。")
        }
        guard vpn.canSwitchNodes(for: profile.id) else {
            throw IntentFailure.message("当前状态无法切换节点，请稍后重试。")
        }
        vpn.selectMember(profileID: profile.id, group: group, member: member)
        try await waitForRouteChange(vpn)
    }

    @MainActor private static func waitUntilReady(_ vpn: PrototypeVPN) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while vpn.busy || vpn.switchingProfile {
            guard ContinuousClock.now < deadline else {
                throw IntentFailure.message("应用正在处理其他 VPN 操作，请稍后重试。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @MainActor private static func waitForRouteChange(_ vpn: PrototypeVPN) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while vpn.routeChangesInFlight > 0 || vpn.busy || vpn.switchingProfile {
            guard ContinuousClock.now < deadline else {
                throw IntentFailure.message("路由变更超时，请查看应用状态。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    #endif
}

struct GetVPNStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "查询 LuckyClash 状态"
    static let description = IntentDescription("查询当前 VPN 连接状态、分流模式与活动配置。")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        #if os(macOS)
        let data = try await IntentControl.run(tool: "get_vpn_status")
        let status = data.objectValue?["status"]?.stringValue ?? "unknown"
        let mode = data.objectValue?["mode"]?.stringValue ?? "rule"
        let profileName = data.objectValue?["activeProfile"]?.objectValue?["name"]?.stringValue ?? "未选择配置"
        return .result(value: "状态：\(status)，模式：\(mode)，配置：\(profileName)")
        #else
        return .result(value: await IntentControl.statusSummary())
        #endif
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
        #if os(macOS)
        _ = try await IntentControl.run(tool: "connect_vpn")
        #else
        try await IntentControl.connect()
        #endif
        return .result()
    }
}

struct DisconnectVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "断开 LuckyClash"
    static let description = IntentDescription("断开当前 VPN 连接。")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        #if os(macOS)
        _ = try await IntentControl.run(tool: "disconnect_vpn")
        #else
        try await IntentControl.disconnect()
        #endif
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
        #if os(macOS)
        _ = try await IntentControl.run(tool: "set_traffic_mode", arguments: [
            "mode": .string(mode.rawValue)
        ])
        #else
        guard let trafficMode = TrafficMode(rawValue: mode.rawValue) else {
            throw IntentFailure.message("不支持的分流模式：\(mode.rawValue)")
        }
        try await IntentControl.setMode(trafficMode)
        #endif
        return .result()
    }
}

struct SelectVPNGroupIntent: AppIntent {
    static let title: LocalizedStringResource = "选择 LuckyClash 策略组节点"
    static let openAppWhenRun = true
    @Parameter(title: "策略组名称") var group: String
    @Parameter(title: "成员名称") var member: String

    @MainActor func perform() async throws -> some IntentResult {
        #if os(macOS)
        _ = try await IntentControl.run(tool: "select_group_member", arguments: [
            "group": .string(group),
            "member": .string(member)
        ])
        #else
        try await IntentControl.selectGroupMember(group: group, member: member)
        #endif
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
