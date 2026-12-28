import Foundation
import Observation
import ServiceManagement

enum LoginItemStatus: Equatable, Sendable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
    case failed(String)

    var isEnabled: Bool {
        self == .enabled
    }

    var needsSystemSettingsAction: Bool {
        switch self {
        case .requiresApproval, .failed:
            true
        case .enabled, .notRegistered, .notFound:
            false
        }
    }

    var description: String {
        switch self {
        case .enabled:
            "已在系统设置中允许，登录 macOS 时将自动启动。"
        case .notRegistered:
            "未开启登录自启。"
        case .requiresApproval:
            "需要在「系统设置 → 通用 → 登录项」中手动批准。"
        case .notFound:
            "未找到应用登录项配置，请确认应用位于 /Applications 目录。"
        case .failed(let message):
            "设置登录自启失败：\(message)"
        }
    }
}

protocol LoginItemDriver: Sendable {
    func currentStatus() -> LoginItemStatus
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

nonisolated struct SMAppServiceLoginItemDriver: LoginItemDriver {
    func currentStatus() -> LoginItemStatus {
        Self.map(SMAppService.mainApp.status)
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func map(_ status: SMAppService.Status) -> LoginItemStatus {
        switch status {
        case .enabled:
            .enabled
        case .notRegistered:
            .notRegistered
        case .requiresApproval:
            .requiresApproval
        case .notFound:
            .notFound
        @unknown default:
            .notRegistered
        }
    }
}

@MainActor
@Observable
final class MacLoginItemService {
    private(set) var status: LoginItemStatus = .notRegistered
    private(set) var busy = false

    @ObservationIgnored private let driver: any LoginItemDriver

    init(driver: any LoginItemDriver = SMAppServiceLoginItemDriver()) {
        self.driver = driver
        refresh()
    }

    var isEnabled: Bool {
        status.isEnabled
    }

    func refresh() {
        status = driver.currentStatus()
    }

    func setEnabled(_ enabled: Bool) {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if enabled {
                try driver.register()
            } else {
                try driver.unregister()
            }
            status = driver.currentStatus()
        } catch {
            let latest = driver.currentStatus()
            if latest == .requiresApproval {
                status = .requiresApproval
            } else {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func openSystemSettings() {
        driver.openSystemSettings()
    }
}
