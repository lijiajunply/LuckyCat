# Spec：iCloud 自动同步

## 1. 基础环境与 Entitlements 要求

- **最低系统**：iOS 17.0+ / macOS 15.0+（原生支持 `CKSyncEngine`）。
- **CloudKit 容器**：`iCloud.com.luckyfish.LuckyClash`（iOS 主 App 与 macOS 主 App 共享同一容器；PacketTunnel / System Extension **不接入** CloudKit，避免扩展内存膨胀与权限复杂度）。
- **Entitlements 变更**：
  - `Config/LuckyClash.entitlements` 与 `Config/macOS/App.entitlements` 新增：
    - `com.apple.developer.icloud-container-identifiers`: `["iCloud.com.luckyfish.LuckyClash"]`
    - `com.apple.developer.icloud-services`: `["CloudKit"]`
    - `aps-environment`: `development` / `production`（用于静默推送及时唤醒）

---

## 2. CloudKit Schema 定义（Private Database）

自定义 Zone：`LuckyClashSyncZone`（支持原子批处理与独立 `CKSyncEngine.State` 持久化）。

### 2.1 Record 类型与字段

#### 1) `LCProfile`（每份配置一条记录，RecordName = `profile-<UUID>`）
| 字段名 | 类型 | 说明 |
| --- | --- | --- |
| `schemaVersion` | `Int64` | 当前为 `1` |
| `profileID` | `String` | UUID 字符串 |
| `encryptionMode` | `String` | `"keychain"` / `"passphrase"` / `"none"` |
| `encryptedMetadata` | `Bytes` | 加密后的 JSON（含 `name`, `sourceURL`, `updateInterval`, `engine`, `customDraft`, `perProfileOverrides` 等，不含设备本地绝对路径） |
| `yamlAsset` | `CKAsset?` | LZFSE 压缩 + AES-GCM 加密后的 Clash YAML 二进制 |
| `contentHash` | `String` | 明文 Metadata + YAML 的 SHA-256 十六进制摘要 |
| `modifiedAt` | `Date` | 客户端逻辑修改时间 |
| `modifiedByDevice` | `String` | 设备友好名称（如 `"iPhone 16 Pro"`，用于冲突提示） |
| `deletedAt` | `Date?` | 软删除墓碑时间；非空表示已删除（30 天后可清理） |

#### 2) `LCGlobalOverrides`（单例记录，RecordName = `global-overrides`）
| 字段名 | 类型 | 说明 |
| --- | --- | --- |
| `schemaVersion` | `Int64` | 当前为 `1` |
| `encryptionMode` | `String` | 加密模式 |
| `encryptedPayload` | `Bytes` | 加密后的 `ConfigurationOverrides` JSON |
| `contentHash` | `String` | SHA-256 |
| `modifiedAt` | `Date` | 修改时间 |
| `modifiedByDevice` | `String` | 修改来源设备 |

#### 3) `LCGroupSelections`（单例记录，RecordName = `group-selections`，仅开启「同步策略组选中节点」时同步）
| 字段名 | 类型 | 说明 |
| --- | --- | --- |
| `schemaVersion` | `Int64` | 当前为 `1` |
| `selectedProfileID` | `String?` | 当前选中配置 UUID |
| `trafficMode` | `String` | `rule` / `global` / `direct` |
| `encryptedSelections` | `Bytes` | `[UUID: [String: String]]`（各配置下的 `group -> member` 映射） |
| `modifiedAt` | `Date` | 修改时间 |

#### 4) `LCPreferences`（单例记录，RecordName = `preferences`）
| 字段名 | 类型 | 说明 |
| --- | --- | --- |
| `schemaVersion` | `Int64` | 当前为 `1` |
| `encryptedPayload` | `Bytes` | 加密后的跨端可移植偏好字典 |
| `modifiedAt` | `Date` | 修改时间 |

---

## 3. 同步范围白名单与设备本地黑名单

### 3.1 纳入同步的偏好键（可移植子集）
复用 [ProfileBackup.swift](../../LuckyClash/Services/ProfileBackup.swift) 的 `preferenceKeys` 并剔除设备专属项：
- UI 与列表偏好：`hideOutboundIP`, `strategyGroupTabs`, `nodeGridLayout`, `hideTimedOutNodes`, `nodeSortOrder`, `closeConnectionsOnNodeSwitch`, `AppAppearance.modeKey`, `AppAppearance.accentKey`
- 测速与订阅请求：`latencyTestURL`, `ClashDelayRequest.timeoutKey`, `RemoteImport.userAgentModeKey`, `RemoteImport.customUserAgentKey`, `RemoteImport.verifyCertificateKey`
- Geo 源策略：`ClashGeodata.geoIPSourceKey`, `ClashGeodata.geoSiteSourceKey`, `ClashGeodata.updateIntervalKey`

### 3.2 严格禁止同步（仅限本机）
- VPN 连接状态、System Extension 安装与授权状态
- macOS 本地代理端口、系统代理开关、忽略列表、登录自启、菜单栏网速偏好
- 局域网共享开关、端口与鉴权凭据
- TUN 底层设备参数（`tunMTU`、`includeAllNetworks`、`onDemand`、`excludedSSIDs`）
- AI 外部调控（MCP）开关与 Bearer Token
- 未来方案 03 的 MitM CA 私钥（CA 私钥绝不离开生成设备）

---

## 4. 数据模型与服务接口草案

```swift
enum CloudSyncState: Equatable, Sendable {
    case disabled
    case checkingAccount
    case unavailable(reason: String) // 未登录 iCloud / 权限受限 / 空间不足
    case needsPassphrase             // 云端采用自定义口令加密，等待本机解锁
    case syncing
    case idle(lastSyncedAt: Date?, lastDevice: String?)
    case error(String)
}

struct CloudSyncOptions: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var syncProfiles: Bool = true
    var syncOverrides: Bool = true
    var syncGroupSelections: Bool = false // 默认关闭，避免手机和电脑互相抢节点
    var syncPreferences: Bool = true
    var autoReloadOnRemoteChange: Bool = true
    var encryptionMode: SyncEncryptionMode = .iCloudKeychain
}

@MainActor
protocol CloudSyncTransport: Sendable {
    func start() async
    func stop() async
    func scheduleSave(recordIDs: [String])
    func fetchChangesNow() async throws
}
```

---

## 5. 冲突与边界条件处理

1. **首次开启合并（Initial Merge）**：
   - 本地有配置、云端也有配置：按 `profileID` 合并；不同 ID 全部保留；同 ID 且 `contentHash` 不同则走冲突副本机制，绝不静默覆盖。
2. **账号切换 / 退出 iCloud**：
   - 监听 `CKAccountChanged` 通知；退出 iCloud 时立即暂停同步并保留本地全部数据，不删除任何本地配置；切换新 Apple ID 时重置本地 `CKSyncEngine.State` 与 `changeTag`。
3. **iCloud 配额满 / 限流（`CKError.quotaExceeded` / `.requestRateLimited`）**：
   - 遵循 `CKErrorRetryAfterKey` 自动指数退避；配额满时停止重试并在 UI 展示明确中文提示。
4. **单配置大小上限**：
   - 保持与 `ClashImport.maximumBytes`（8 MB）一致；压缩后 `CKAsset` 远低于 CloudKit 限制（50 MB）。
5. **Tombstone 清理**：
   - 软删除记录保留 30 天，避免长时间离线设备重新上线导致已删配置复活；超过 30 天由任一活跃客户端在后台顺带物理清理。

---

## 6. 非目标（Non-Goals）

- 不替代现有的手动导出/WebDAV 加密备份功能（两者并存，手动备份作为冷备与跨 Apple ID 迁移手段）。
- 不同步实时连接日志、请求历史、测速延迟缓存与 GeoIP/GeoSite 二进制文件。
- 不支持 Android/Windows 等非 Apple 平台的实时 CloudKit 同步（跨生态仍通过 WebDAV 备份实现）。
