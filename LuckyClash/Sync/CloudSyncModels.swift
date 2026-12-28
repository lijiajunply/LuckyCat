import Foundation
#if os(macOS)
import SystemConfiguration
#else
import UIKit
#endif

nonisolated enum CloudSyncConstants {
    static let containerIdentifier = "iCloud.com.luckyfish.LuckyClash"
    static let zoneName = "LuckyClashSyncZone"
    static let schemaVersion: Int64 = 1
    static let tombstoneRetentionInterval: TimeInterval = 30 * 24 * 3600
    static let defaultDebounceInterval: Duration = .milliseconds(1500)

    enum RecordType {
        static let profile = "LCProfile"
        static let globalOverrides = "LCGlobalOverrides"
        static let groupSelections = "LCGroupSelections"
        static let preferences = "LCPreferences"
    }

    enum RecordName {
        static let globalOverrides = "global-overrides"
        static let groupSelections = "group-selections"
        static let preferences = "preferences"
        static let profilePrefix = "profile-"

        static func profile(_ id: UUID) -> String {
            profilePrefix + id.uuidString
        }

        static func profileID(from recordName: String) -> UUID? {
            guard recordName.hasPrefix(profilePrefix) else { return nil }
            return UUID(uuidString: String(recordName.dropFirst(profilePrefix.count)))
        }
    }
}

nonisolated enum ChangeOrigin: String, Codable, Equatable, Sendable {
    case local
    case remoteSync
}

nonisolated enum SyncEncryptionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case iCloudKeychain = "keychain"
    case passphrase = "passphrase"
    case none = "none"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iCloudKeychain: "iCloud 钥匙串自动密钥"
        case .passphrase: "自定义同步口令"
        case .none: "不启用额外加密"
        }
    }

    var description: String {
        switch self {
        case .iCloudKeychain:
            "自动生成 256 位随机密钥并通过 iCloud 钥匙串在您的设备间同步，无需手动输入口令。"
        case .passphrase:
            "使用您设置的同步口令派生加密密钥，口令仅保存在本机钥匙串，不会上传至 iCloud。"
        case .none:
            "仅依赖 Apple CloudKit 私有数据库传输与存储保护，不进行额外端到端加密。"
        }
    }
}

nonisolated enum CloudSyncEntityKind: String, Codable, Equatable, Hashable, Sendable {
    case profile
    case globalOverrides
    case groupSelections
    case preferences

    var title: String {
        switch self {
        case .profile: "配置"
        case .globalOverrides: "全局覆写"
        case .groupSelections: "策略组选择"
        case .preferences: "偏好设置"
        }
    }
}

nonisolated enum CloudSyncState: Equatable, Sendable {
    case disabled
    case checkingAccount
    case unavailable(reason: String)
    case needsPassphrase
    case syncing
    case idle(lastSyncedAt: Date?, lastDevice: String?)
    case error(String)

    var title: String {
        switch self {
        case .disabled: "未启用"
        case .checkingAccount: "正在检查 iCloud 状态…"
        case .unavailable: "iCloud 不可用"
        case .needsPassphrase: "需要同步口令"
        case .syncing: "正在同步…"
        case .idle: "已同步"
        case .error: "同步出错"
        }
    }
}

nonisolated struct CloudSyncOptions: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var syncProfiles: Bool = true
    var syncOverrides: Bool = true
    var syncGroupSelections: Bool = false
    var syncPreferences: Bool = true
    var autoReloadOnRemoteChange: Bool = true
    var encryptionMode: SyncEncryptionMode = .iCloudKeychain
}

nonisolated struct SyncConflictItem: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let entityKind: CloudSyncEntityKind
    let entityID: String
    let title: String
    let localDevice: String
    let remoteDevice: String
    let conflictCopyProfileID: UUID?
    let conflictCopyName: String?
    let summary: String
    let occurredAt: Date
    var resolved: Bool

    init(
        id: UUID = UUID(),
        entityKind: CloudSyncEntityKind,
        entityID: String,
        title: String,
        localDevice: String,
        remoteDevice: String,
        conflictCopyProfileID: UUID? = nil,
        conflictCopyName: String? = nil,
        summary: String,
        occurredAt: Date = Date(),
        resolved: Bool = false
    ) {
        self.id = id
        self.entityKind = entityKind
        self.entityID = entityID
        self.title = title
        self.localDevice = localDevice
        self.remoteDevice = remoteDevice
        self.conflictCopyProfileID = conflictCopyProfileID
        self.conflictCopyName = conflictCopyName
        self.summary = summary
        self.occurredAt = occurredAt
        self.resolved = resolved
    }
}

nonisolated struct SyncHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    enum Direction: String, Codable, Equatable, Sendable {
        case upload
        case download
        case conflict
        case system
    }

    let id: UUID
    let timestamp: Date
    let direction: Direction
    let summary: String
    let deviceName: String?

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        direction: Direction,
        summary: String,
        deviceName: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.summary = summary
        self.deviceName = deviceName
    }
}

nonisolated struct CloudSyncRemoteUpdateBanner: Equatable, Sendable {
    let profileID: UUID?
    let profileName: String
    let deviceName: String?
    let updatedAt: Date
    let message: String
}

nonisolated enum CloudSyncAccountStatus: Equatable, Sendable {
    case available
    case noAccount
    case restricted
    case couldNotDetermine(String)
    case temporarilyUnavailable(String)

    var unavailableReason: String? {
        switch self {
        case .available: nil
        case .noAccount: "未登录 iCloud 账号，请在系统设置中登录 Apple ID 后再启用同步。"
        case .restricted: "当前设备的 iCloud 权限受限，无法使用自动同步。"
        case .couldNotDetermine(let detail): detail.isEmpty ? "无法确认 iCloud 账号状态，请稍后重试。" : detail
        case .temporarilyUnavailable(let detail): detail.isEmpty ? "iCloud 服务暂时不可用，请稍后重试。" : detail
        }
    }
}

nonisolated enum CloudSyncAccountChange: Equatable, Sendable {
    case signIn
    case switchAccounts
    case signOut
}

/// Portable subset of a Profile synced across devices. Excludes local file paths
/// and local snapshot revision UUIDs.
nonisolated struct SyncProfileMetadata: Codable, Equatable, Sendable {
    var profileID: UUID
    var name: String
    var sourceURL: URL?
    var engine: Profile.Engine
    var autoUpdate: Bool?
    var updateIntervalOverrideHours: Int?
    var subscription: Profile.Subscription?
    var overrides: ConfigurationOverrides?
    var customRecipe: CustomProfileRecipe?
    var selectedNodeName: String?
    var clashGroup: String?
    var clashSelectedMember: String?

    @MainActor init(from profile: Profile) {
        self.profileID = profile.id
        self.name = profile.name
        self.sourceURL = profile.sourceURL
        self.engine = profile.resolvedEngine
        self.autoUpdate = profile.autoUpdate
        self.updateIntervalOverrideHours = profile.updateIntervalOverrideHours
        self.subscription = profile.subscription
        self.overrides = profile.overrides
        if var recipe = profile.customRecipe {
            recipe.sourceRevisions = nil
            self.customRecipe = recipe
        } else {
            self.customRecipe = nil
        }
        self.selectedNodeName = profile.selectedNode?.name
        self.clashGroup = profile.clashGroup
        self.clashSelectedMember = profile.clashSelectedMember
    }
}

nonisolated struct ProfileSyncRecord: Equatable, Sendable {
    var schemaVersion: Int64 = CloudSyncConstants.schemaVersion
    var profileID: UUID
    var encryptionMode: SyncEncryptionMode
    var encryptedMetadata: Data
    var yamlAssetData: Data?
    var contentHash: String
    var modifiedAt: Date
    var modifiedByDevice: String
    var deletedAt: Date?

    var recordName: String { CloudSyncConstants.RecordName.profile(profileID) }
}

nonisolated struct GlobalOverridesSyncRecord: Equatable, Sendable {
    var schemaVersion: Int64 = CloudSyncConstants.schemaVersion
    var encryptionMode: SyncEncryptionMode
    var encryptedPayload: Data
    var contentHash: String
    var modifiedAt: Date
    var modifiedByDevice: String

    var recordName: String { CloudSyncConstants.RecordName.globalOverrides }
}

nonisolated struct GroupSelectionsPayload: Codable, Equatable, Sendable {
    var selectionsByProfile: [String: [String: String]]
}

nonisolated struct GroupSelectionsSyncRecord: Equatable, Sendable {
    var schemaVersion: Int64 = CloudSyncConstants.schemaVersion
    var encryptionMode: SyncEncryptionMode
    var selectedProfileID: UUID?
    var trafficMode: TrafficMode
    var encryptedSelections: Data
    var contentHash: String
    var modifiedAt: Date
    var modifiedByDevice: String

    var recordName: String { CloudSyncConstants.RecordName.groupSelections }
}

nonisolated struct PreferencesSyncRecord: Equatable, Sendable {
    var schemaVersion: Int64 = CloudSyncConstants.schemaVersion
    var encryptionMode: SyncEncryptionMode
    var encryptedPayload: Data
    var contentHash: String
    var modifiedAt: Date
    var modifiedByDevice: String

    var recordName: String { CloudSyncConstants.RecordName.preferences }
}

nonisolated enum SyncRecordPayload: Equatable, Sendable {
    case profile(ProfileSyncRecord)
    case globalOverrides(GlobalOverridesSyncRecord)
    case groupSelections(GroupSelectionsSyncRecord)
    case preferences(PreferencesSyncRecord)

    var recordName: String {
        switch self {
        case .profile(let record): record.recordName
        case .globalOverrides(let record): record.recordName
        case .groupSelections(let record): record.recordName
        case .preferences(let record): record.recordName
        }
    }

    var recordType: String {
        switch self {
        case .profile: CloudSyncConstants.RecordType.profile
        case .globalOverrides: CloudSyncConstants.RecordType.globalOverrides
        case .groupSelections: CloudSyncConstants.RecordType.groupSelections
        case .preferences: CloudSyncConstants.RecordType.preferences
        }
    }

    var contentHash: String {
        switch self {
        case .profile(let record): record.contentHash
        case .globalOverrides(let record): record.contentHash
        case .groupSelections(let record): record.contentHash
        case .preferences(let record): record.contentHash
        }
    }

    var modifiedAt: Date {
        switch self {
        case .profile(let record): record.modifiedAt
        case .globalOverrides(let record): record.modifiedAt
        case .groupSelections(let record): record.modifiedAt
        case .preferences(let record): record.modifiedAt
        }
    }

    var modifiedByDevice: String {
        switch self {
        case .profile(let record): record.modifiedByDevice
        case .globalOverrides(let record): record.modifiedByDevice
        case .groupSelections(let record): record.modifiedByDevice
        case .preferences(let record): record.modifiedByDevice
        }
    }
}

nonisolated struct SyncedPreferenceValue: Codable, Equatable, Sendable {
    enum Value: Codable, Equatable, Sendable {
        case bool(Bool)
        case int(Int)
        case string(String)
    }

    let key: String
    let value: Value
}

/// Whitelist & blacklist enforcement for portable cross-device preferences.
nonisolated enum SyncedPreferencesPolicy {
    static let boolKeys: Set<String> = [
        "hideOutboundIP",
        "strategyGroupTabs",
        "nodeGridLayout",
        "hideTimedOutNodes",
        "closeConnectionsOnNodeSwitch",
        RemoteImport.verifyCertificateKey
    ]

    static let integerKeys: Set<String> = [
        ClashDelayRequest.timeoutKey,
        ClashGeodata.updateIntervalKey
    ]

    static let stringKeys: Set<String> = [
        "nodeSortOrder",
        "latencyTestURL",
        AppAppearance.modeKey,
        AppAppearance.accentKey,
        RemoteImport.userAgentModeKey,
        RemoteImport.customUserAgentKey,
        ClashGeodata.geoIPSourceKey,
        ClashGeodata.geoSiteSourceKey
    ]

    static let allowedKeys: Set<String> = boolKeys.union(integerKeys).union(stringKeys)

    /// Explicitly forbidden device-local keys that must never leave the device.
    static let blacklistedKeys: Set<String> = [
        TunnelNetworkOptions.ipv6Mode,
        TunnelNetworkOptions.queryMode,
        TunnelNetworkOptions.mtu,
        TunnelNetworkOptions.includeAllNetworks,
        TunnelNetworkOptions.bypassPrivate,
        TunnelNetworkOptions.statisticsProxyOnly,
        TunnelNetworkOptions.onDemand,
        TunnelNetworkOptions.excludedSSIDs,
        TunnelNetworkOptions.macTunEnabled,
        TunnelNetworkOptions.macSystemProxyEnabled,
        TunnelNetworkOptions.macProxyPort,
        TunnelNetworkOptions.macSystemProxyBypass,
        "menuBarShowSpeed",
        "menuBarSpeedStyle",
        "aiControlEnabled",
        "aiControlMCPEnabled",
        "aiControlToken",
        "proxyShareEnabled",
        "proxySharePort",
        "proxyShareAuth",
        "mitmCAPrivateKey"
    ]

    static func isAllowed(_ key: String) -> Bool {
        allowedKeys.contains(key) && !blacklistedKeys.contains(key)
    }

    static func capture(from defaults: UserDefaults) -> [String: SyncedPreferenceValue.Value] {
        var result: [String: SyncedPreferenceValue.Value] = [:]
        for key in allowedKeys.sorted() {
            guard isAllowed(key), let raw = defaults.object(forKey: key) else { continue }
            if boolKeys.contains(key) {
                if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    result[key] = .bool(number.boolValue)
                }
            } else if integerKeys.contains(key) {
                if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    result[key] = .int(number.intValue)
                }
            } else if stringKeys.contains(key) {
                if let string = raw as? String {
                    result[key] = .string(string)
                }
            }
        }
        return result
    }

    static func filter(_ values: [String: SyncedPreferenceValue.Value]) -> [String: SyncedPreferenceValue.Value] {
        var filtered: [String: SyncedPreferenceValue.Value] = [:]
        for (key, value) in values {
            guard isAllowed(key) else { continue }
            switch (value, boolKeys.contains(key), integerKeys.contains(key), stringKeys.contains(key)) {
            case (.bool, true, _, _), (.int, _, true, _), (.string, _, _, true):
                filtered[key] = value
            default:
                continue
            }
        }
        return filtered
    }

    static func apply(_ values: [String: SyncedPreferenceValue.Value], to defaults: UserDefaults) {
        let safe = filter(values)
        for key in allowedKeys {
            guard let value = safe[key] else { continue }
            switch value {
            case .bool(let flag): defaults.set(flag, forKey: key)
            case .int(let number): defaults.set(number, forKey: key)
            case .string(let text): defaults.set(text, forKey: key)
            }
        }
    }

    static func canonicalData(for values: [String: SyncedPreferenceValue.Value]) throws -> Data {
        let safe = filter(values)
        let ordered = safe.keys.sorted().compactMap { key in
            safe[key].map { SyncedPreferenceValue(key: key, value: $0) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(ordered)
    }

    static func decode(from data: Data) throws -> [String: SyncedPreferenceValue.Value] {
        let items = try JSONDecoder().decode([SyncedPreferenceValue].self, from: data)
        var map: [String: SyncedPreferenceValue.Value] = [:]
        for item in items where isAllowed(item.key) {
            map[item.key] = item.value
        }
        return filter(map)
    }
}

nonisolated struct ProfileLibraryChangeEvent: Equatable, Sendable {
    var origin: ChangeOrigin
    var changedProfileIDs: Set<UUID> = []
    var deletedProfileIDs: Set<UUID> = []
    var overridesChanged: Bool = false
    var selectionsChanged: Bool = false
    var preferencesChanged: Bool = false
}

enum SyncDeviceInfo {
    static var currentDeviceName: String {
        #if os(macOS)
        if let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !computerName.isEmpty {
            return computerName
        }
        let hostName = ProcessInfo.processInfo.hostName
        return hostName.isEmpty ? "Mac" : hostName
        #else
        return UIDevice.current.name
        #endif
    }
}

nonisolated enum CloudSyncTransportError: LocalizedError, Equatable, Sendable {
    case quotaExceeded
    case rateLimited(retryAfter: TimeInterval)
    case notAuthenticated
    case networkUnavailable
    case serverRecordChanged(recordName: String)
    case zoneNotFound
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .quotaExceeded:
            "iCloud 存储空间不足，请清理 iCloud 空间后重试。"
        case .rateLimited(let retryAfter):
            "iCloud 请求过于频繁，将在 \(max(1, Int(retryAfter.rounded()))) 秒后自动重试。"
        case .notAuthenticated:
            "未登录 iCloud 账号，请在系统设置中登录 Apple ID。"
        case .networkUnavailable:
            "网络连接不可用，恢复联网后将自动继续同步。"
        case .serverRecordChanged:
            "云端记录已发生变更，正在协调冲突。"
        case .zoneNotFound:
            "云端同步分区尚未就绪，正在重新初始化。"
        case .unknown(let message):
            message
        }
    }
}

@MainActor
protocol CloudSyncTransportDelegate: AnyObject {
    func transportDidUpdateEngineState(_ serialization: Data)
    func transportDidChangeAccount(_ change: CloudSyncAccountChange)
    func transportDidReceiveRecords(_ records: [SyncRecordPayload], systemFields: [String: Data]) async
    func transportDidReceiveDeletions(_ recordNames: [String]) async
    func transportDidSaveRecord(recordName: String, systemFields: Data?, contentHash: String)
    func transportDidDeleteRecord(recordName: String)
    func transportDidEncounterServerConflict(recordName: String, serverRecord: SyncRecordPayload, serverSystemFields: Data?) async
    func transportDidFail(recordName: String?, error: CloudSyncTransportError)
    func transportBuildRecord(for recordName: String) async -> (payload: SyncRecordPayload, systemFields: Data?)?
    func transportDidBeginSyncActivity()
    func transportDidEndSyncActivity()
}

@MainActor
protocol CloudSyncTransport: Sendable {
    func setDelegate(_ delegate: (any CloudSyncTransportDelegate)?)
    func accountStatus() async -> CloudSyncAccountStatus
    func start() async
    func stop() async
    func scheduleSave(recordIDs: [String])
    func scheduleDelete(recordIDs: [String])
    func fetchChangesNow() async throws
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async
    func resetLocalState() async
}
