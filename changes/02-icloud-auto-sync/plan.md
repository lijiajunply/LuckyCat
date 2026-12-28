# Plan：iCloud 自动同步

## 1. 分阶段实施路线

### Milestone 1：同步数据模型、加密层与本地元数据（预计 2 天）
- 定义 `CloudSyncOptions`、`CloudSyncState`、`SyncMetadataStore`（持久化 `changeTag`、`lastSyncedHash`、`tombstones` 与 `CKSyncEngine.State`）。
- 实现 `SyncCryptoBox`（复用 `BackupEncryption` 的 AES-256-GCM + LZFSE 压缩，支持 iCloud Keychain 自动密钥与自定义口令双模式）。
- 抽出 `ProfileLibrary` 的变更通知钩子与 `origin: ChangeOrigin`（`.local` / `.remoteSync`）标记以防回环。

### Milestone 2：CloudKit `CKSyncEngine` 引擎与冲突解决（预计 3 天）
- 实现 `CloudKitSyncTransport`（封装 `CKSyncEngine`、`CKSyncEngineDelegate`、`LuckyClashSyncZone` 管理、退避重试与账号状态监听）。
- 实现 `CloudSyncService` 核心协调器：1.5s 防抖队列、首次开启合并策略、Profile 冲突副本生成、Overrides/Preferences LWW 合并、软删除墓碑传播。
- 接入 `PrototypeVPN` 活动配置热重载与非打扰横幅通知。

### Milestone 3：双端 UI 与 Entitlements 配置（预计 2 天）
- 配置 iOS & macOS CloudKit Entitlements 与远程通知静默推送注册。
- 实现 `CloudSyncSettingsView`（状态卡片、同步范围开关、加密模式管理、冲突列表与一键覆盖/重拉维护入口）。
- 在 `SettingsPage` 接入入口，在配置页增加冲突提示横幅。

### Milestone 4：自动化测试与双端真机验证（预计 2 天）
- 完成纯内存 Transport 替身的全量单元测试。
- 在 CloudKit Development 环境完成 iPhone + Mac 真机 `SYNC-01..06` 验收，验证无回环、无数据丢失、热重载平滑。

---

## 2. 涉及文件变更清单

### 新增文件
- `LuckyClash/Sync/CloudSyncModels.swift` — 同步状态、选项、冲突记录与变更来源定义
- `LuckyClash/Sync/SyncCryptoBox.swift` — LZFSE + AES-GCM 端到端加密与 iCloud Keychain 密钥管理
- `LuckyClash/Sync/SyncMetadataStore.swift` — 本地同步状态、changeTag、Hash 与墓碑持久化
- `LuckyClash/Sync/CloudKitSyncTransport.swift` — `CKSyncEngine` 封装与 CloudKit Record/Asset 编解码
- `LuckyClash/Sync/CloudSyncService.swift` — 核心防抖、合并、冲突处理与热重载协调器
- `LuckyClash/Widgets/Settings/CloudSyncSettingsView.swift` — 双端共享 iCloud 同步设置与冲突管理页面
- `LuckyClashTests/CloudSyncTests.swift` — 加密、防回环、冲突、过滤与热重载全量单测

### 修改文件
- `LuckyClash/Models/ProfileLibrary.swift` — 增加本地变更通知回调与 `ChangeOrigin` 防回环标记
- `LuckyClash/Services/PrototypeVPN.swift` — 持有并接入 `CloudSyncService`，响应远端活动配置热重载
- `LuckyClash/Pages/SettingsPage.swift` — 添加「iCloud 同步」入口
- `LuckyClash/App/LuckyClashApp.swift` & `LuckyClashMac/LuckyClashMacApp.swift` — 注册静默推送回调以唤醒 `CKSyncEngine`
- `Config/LuckyClash.entitlements` & `Config/macOS/App.entitlements` — 启用 CloudKit 容器与推送权限

---

## 3. 风险与回滚策略

| 风险 | 影响 | 缓解与回滚 |
| --- | --- | --- |
| 新设备误将空库同步覆盖老设备云端数据 | 严重数据丢失 | 强制规定首次同步为只增不删的 Merge 模式；且同步功能默认关闭，并保留手动备份入口 |
| 同步回环导致反复读写与高额 CloudKit 请求 | 耗电、触发限流 | 双重护栏：`ChangeOrigin.remoteSync` 标记 + 内容 SHA-256 去重 + 1.5s 防抖 |
| 用户忘记自定义同步口令 | 新设备无法解密云端数据 | 默认推荐「iCloud 钥匙串自动密钥」零口令体验；自定义口令模式提供「用本机数据重置云端密钥」恢复入口 |
| 开发者账号未配置 CloudKit 容器导致无签名测试构建失败 | 阻塞 CI/本地单测 | 所有单元测试使用 `CloudSyncTransport` 内存替身，不依赖真实 CloudKit 权限 |
