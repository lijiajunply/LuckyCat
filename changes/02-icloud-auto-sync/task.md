# Task Checklist：iCloud 自动同步

## Phase 1：基础模型、加密与本地元数据
- [x] 新增 `LuckyClash/Sync/CloudSyncModels.swift`，定义 `CloudSyncState`、`CloudSyncOptions`、`SyncConflictItem`、`SyncEncryptionMode` 与 `ChangeOrigin`。
- [x] 新增 `LuckyClash/Sync/SyncCryptoBox.swift`，实现 LZFSE 压缩 + AES-256-GCM 加密，支持 iCloud Keychain 自动密钥与自定义口令双模式。
- [x] 新增 `LuckyClash/Sync/SyncMetadataStore.swift`，原子化持久化 `CKSyncEngine.State`、`recordSystemFields`、`lastSyncedHash` 与 30 天软删除墓碑。
- [x] 在 `LuckyClash/Models/ProfileLibrary.swift` 接入变更通知与 `ChangeOrigin` 标记。

## Phase 2：CloudKit 引擎与冲突协调
- [x] 新增 `LuckyClash/Sync/CloudKitSyncTransport.swift`，实现 `CKSyncEngine` 委托、`LuckyClashSyncZone` 管理、`LCProfile`/`LCGlobalOverrides`/`LCGroupSelections`/`LCPreferences` 编解码与 `CKAsset` 读写。
- [x] 新增 `LuckyClash/Sync/CloudSyncService.swift`：
  - [x] 实现 1.5s 防抖队列与 SHA-256 变更去重。
  - [x] 实现首次开启 Merge 策略（绝不用空库覆盖云端）。
  - [x] 实现 Profile 冲突副本生成与 Overrides/Preferences LWW 合并。
  - [x] 实现账号变更监听（`CKAccountChanged`）与限流/配额错误处理。
- [x] 在 `LuckyClash/Services/PrototypeVPN.swift` 中连接远端变更与活动配置无断网热重载（及手动应用横幅状态）。

## Phase 3：权限配置与双端 UI
- [x] 更新 `Config/LuckyClash.entitlements` 与 `Config/macOS/App.entitlements` 添加 CloudKit 容器与静默推送权限。
- [x] 在 iOS/macOS App 入口注册远程静默通知转发给 `CloudSyncService`。
- [x] 新增 `LuckyClash/Widgets/Settings/CloudSyncSettingsView.swift`，实现状态卡片、同步范围开关、加密模式设置、冲突查看与云端重置维护入口。
- [x] 在 `SettingsPage.swift` 增加「iCloud 同步」导航项，并在配置页增加冲突提示横幅。

## Phase 4：测试与双端真机验收
- [x] 编写 `LuckyClashTests/CloudSyncTests.swift`，覆盖加密、防回环、冲突副本、黑名单过滤、防抖与热重载联动单测。
- [x] 运行 iOS & macOS 全量单元测试确保全部通过。
- [ ] 在 CloudKit Development 环境完成 iPhone + Mac 真机 `SYNC-01` ~ `SYNC-06` 验收并记录结果（需登录测试 Apple ID 的双真机环境手动验证）。
