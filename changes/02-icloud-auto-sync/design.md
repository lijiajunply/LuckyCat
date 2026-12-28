# Design：iCloud 自动同步（CloudKit 增量同步 + 可选端到端加密）

## 1. 背景与目标

当前 LuckyClash 仅支持手动打包备份与恢复（[ProfileBackup.swift](../../LuckyClash/Services/ProfileBackup.swift)、[BackupRestoreView.swift](../../LuckyClash/Widgets/Settings/BackupRestoreView.swift)），用户同时使用 iPhone、iPad 与 Mac 时，新增订阅、修改覆写规则或添加自定义规则都需要手动导出再导入，与 Surge / Shadowrocket 的「改完即多端生效」体验存在明显差距。

本方案设计一套**基于 Apple 原生 `CKSyncEngine`（CloudKit Private Database）的增量自动同步体系**：
1. **细粒度同步**：按 `Profile`、`GlobalOverrides`、`SyncedPreferences` 独立 Record 同步，大体积 Clash YAML 通过 `CKAsset` 传输，避免单文件覆盖导致的全量冲突。
2. **安全优先**：支持使用 iCloud Keychain 同步密钥或自定义口令进行客户端 **AES-256-GCM 端到端加密**，云端不落盘明文节点凭据与订阅 Token。
3. **无感热重载**：远端拉取到当前活动配置或覆写变更时，可自动触发 LuckyClash 现有的无断网热重载通道，不中断现有连接。
4. **设备本地状态严格隔离**：绝不同步 VPN 授权、System Extension 状态、端口、本地路径、AI MCP Token 或未来 MitM CA 私钥。

---

## 2. 总体架构

```mermaid
flowchart TB
    subgraph DeviceA["设备 A (iOS / macOS)"]
        UI_A["UI / ProfileLibrary / Overrides"]
        SyncMgrA["CloudSyncService (@MainActor)<br/>变更防抖 · 冲突协调 · 状态发布"]
        CryptoA["SyncCryptoBox<br/>AES-256-GCM (Keychain/口令)"]
        EngineA["CKSyncEngine<br/>离线队列 · 增量 Token · 重试退避"]
        LocalStoreA["本地存储 + SyncMetadataStore<br/>(recordChangeTag / tombstone / hash)"]
    end

    subgraph Cloud["iCloud Private Database (Custom Zone: LuckyClashZone)"]
        Zone["CKRecordZone<br/>LCProfile / LCGlobalOverrides / LCPreferences"]
        Assets["CKAsset Storage<br/>(加密/压缩后的 Clash YAML)"]
        Push["APNs Silent Push<br/>(CKDatabaseSubscription)"]
    end

    subgraph DeviceB["设备 B (macOS / iOS)"]
        EngineB["CKSyncEngine"]
        SyncMgrB["CloudSyncService"]
        HotReload["PrototypeVPN 热重载<br/>(reloadClassified)"]
    end

    UI_A -->|"本地修改 (防抖 1.5s)"| SyncMgrA
    SyncMgrA --> CryptoA
    CryptoA --> EngineA
    SyncMgrA <--> LocalStoreA
    EngineA <-->|"增量 Push / Fetch"| Zone
    Zone --- Assets
    Zone -->|"静默推送"| Push
    Push -->|"唤醒拉取"| EngineB
    EngineB --> SyncMgrB
    SyncMgrB -->|"活动配置变更"| HotReload
```

---

## 3. 核心同步流程

### 3.1 本地变更防抖上传流程

```mermaid
sequenceDiagram
    participant User as 用户操作
    participant Lib as ProfileLibrary
    participant Sync as CloudSyncService
    participant Crypto as SyncCryptoBox
    participant Engine as CKSyncEngine

    User->>Lib: 编辑覆写 / 新增订阅 / 切换节点
    Lib->>Sync: notifyLocalChange(entityID, kind)
    Sync->>Sync: 计算内容 SHA-256，与 lastSyncedHash 比对
    alt 内容未实质变化
        Sync-->>Sync: 忽略（防止同步回环）
    else 内容变化
        Sync->>Sync: 合并 1.5s 防抖窗口，写入待上传队列
        Sync->>Crypto: 加密 Payload / YAML (若开启 E2EE)
        Sync->>Engine: add(pendingRecordZoneChanges: [.saveRecord(id)])
        Engine->>Engine: 按网络状态自动上传（离线自动排队）
        Engine-->>Sync: didSendChanges(savedRecord)
        Sync->>Sync: 持久化最新 systemFields(changeTag) 与 lastSyncedHash
    end
```

### 3.2 远端拉取与冲突解决流程

```mermaid
flowchart TD
    Fetch["CKSyncEngine 收到远端变更<br/>(静默推送 / 启动 / 手动同步)"] --> Decrypt{"校验加密状态与解密"}
    Decrypt -->|"缺少同步口令"| NeedPass["挂起同步，UI 提示输入同步口令"]
    Decrypt -->|"解密成功"| CheckTombstone{"是否为软删除墓碑?"}

    CheckTombstone -->|"是 (deletedAt != nil)"| ApplyDel["从本地移除对应 Profile<br/>(若正处于连接中则先提示或安全切换)"]
    CheckTombstone -->|"否"| Compare{"对比本地 pending 状态与内容 Hash"}

    Compare -->|"本地无未上传修改"| ApplyRemote["直接应用远端数据到本地"]
    Compare -->|"Hash 相同"| Skip["仅更新 changeTag，不触发重写"]
    Compare -->|"双方均有未合并修改 (冲突)"| Strategy{"冲突实体类型?"}

    Strategy -->|"Overrides / Preferences"| LWW["按字段级 / modifiedAt LWW 合并<br/>记录冲突审计日志"]
    Strategy -->|"Profile (YAML/自定义配置)"| ForkCopy["保留最新 modifiedAt 为主版本<br/>将另一端保存为冲突副本<br/>「名称 (冲突 · 设备名)」并提示用户"]

    ApplyRemote --> ActiveCheck{"是否影响当前活动配置/覆写?"}
    ActiveCheck -->|"否"| Done["更新 UI 与同步时间"]
    ActiveCheck -->|"是 & VPN 运行中"| AutoApply{"用户开启「同步后自动热重载」?"}
    AutoApply -->|"是"| Reload["触发无断网热重载"]
    AutoApply -->|"否"| Banner["展示顶部横幅：配置已从 iCloud 更新，点击应用"]
```

---

## 4. UI 与交互设计

### 4.1 设置页「iCloud 同步」页面（双端共享）

```text
┌──────────────────────────────────────────────────────────┐
│  iCloud 同步                                              │
├──────────────────────────────────────────────────────────┤
│  状态卡片                                                 │
│  ┌────────────────────────────────────────────────────┐  │
│  │ ☁️  已同步 · 刚刚 (来自 MacBook Pro)                │  │
│  │     已同步：4 个配置 · 全局覆写 · 偏好设置           │  │
│  │                              [ 立即同步 ]           │  │
│  └────────────────────────────────────────────────────┘  │
│                                                          │
│  总开关                                                   │
│  启用 iCloud 自动同步                           [  ●  ]  │
│                                                          │
│  同步范围                                                 │
│  · 配置与订阅（含自定义聚合）                    [  ●  ]  │
│  · 全局覆写与附加规则                           [  ●  ]  │
│  · 策略组选中节点（关闭可让各设备独立选节点）     [  ○  ]  │
│  · 外观与通用偏好                               [  ●  ]  │
│  · 同步后自动热重载活动配置                     [  ●  ]  │
│                                                          │
│  端到端加密（推荐）                                        │
│  加密模式              [ iCloud 钥匙串自动密钥 ▾ ]        │
│  (可选：iCloud 钥匙串自动密钥 / 自定义同步口令)            │
│  说明：节点凭据与订阅链接在离开设备前经 AES-256-GCM 加密。 │
│                                                          │
│  冲突与维护                                               │
│  · 查看同步历史与冲突记录 (0 个待处理)             >      │
│  · 以本机数据覆盖云端...                                  │
│  · 从云端重新全量拉取...                                  │
└──────────────────────────────────────────────────────────┘
```

### 4.2 冲突提示与非打扰横幅

当某配置发生双端同时编辑冲突时，在配置列表页顶部展示轻提示卡片：
```text
┌──────────────────────────────────────────────────────────┐
│ ⚠️  检测到 1 个配置同步冲突                                │
│ 「主力订阅」在 iPhone 与 Mac 上同时被修改，已保留副本。     │
│ [ 查看对比 ]                              [ 稍后处理 ]    │
└──────────────────────────────────────────────────────────┘
```

---

## 5. 安全与隐私设计

1. **云端零明文选项（默认开启）**：
   - 模式 A（默认，零配置）：生成 256-bit 随机主密钥 `SyncMasterKey`，写入 `kSecAttrSynchronizable = kCFBooleanTrue` 的 iCloud Keychain（仅用户登录同一 Apple ID 且开启 iCloud 钥匙串的设备自动获取）。
   - 模式 B（高安全，自定义口令）：由用户输入同步口令经 PBKDF2/HKDF（复用 [BackupEncryption.swift](../../LuckyClash/Services/BackupEncryption.swift) 密码学原语）派生密钥，不写入 iCloud Keychain，仅存于本机 Keychain。
2. **防回环与防误删保护**：
   - 任何由 `CloudSyncService` 写入本地的变更都带有 `origin = .remoteSync` 标记，绝不会再次触发上传。
   - 首次在新设备开启同步时，采用**合并（Merge）策略**而非覆盖：不会用新设备的空配置库把云端已有配置清空。
3. **存储配额与带宽控制**：
   - YAML 文件在加密前先经 `NSData.CompressionAlgorithm.lzfse` 压缩（通常可缩小 70%~85%），再通过 `CKAsset` 上传，大幅降低 iCloud 空间占用与同步延迟。
   - 仅上传 YAML 原文和元数据，**绝不上传**可重新下载的 `GeoIP.dat`、`GeoSite.dat`、Provider 运行缓存与诊断日志。
