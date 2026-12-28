# Test Plan：iCloud 自动同步

## 1. 单元测试（无网络、纯内存 Transport 替身）

| 测试套件 | 测试用例 | 验证目标 |
| --- | --- | --- |
| `SyncCryptoBoxTests` | Keychain 密钥模式 & 口令模式加解密、LZFSE 压缩往返、错误口令/篡改密文拒绝 | 验证 AES-256-GCM 认证加密正确性与错误分类 |
| `CloudSyncDiffTests` | 相同 `contentHash` 变更抑制、远端写入标记 `origin = .remoteSync` 防回环 | 验证不会出现无限同步死循环 |
| `CloudSyncConflictTests` | 1) 两端新增不同 Profile 合并；2) 同 Profile 冲突生成「冲突副本」；3) Overrides LWW 合并；4) 软删除墓碑阻止旧端复活 | 验证所有冲突分支不丢失用户数据 |
| `CloudSyncFilterTests` | 验证 `LCPreferences` 严格排除设备本地黑名单键（如 `macProxyPort`、MCP Token、按需 SSID） | 防止设备专属设置污染另一端 |
| `CloudSyncDebounceTests` | 连续 10 次快速修改覆写仅合并为 1 次上传调度 | 验证防抖有效降低 CloudKit 请求频次 |
| `CloudSyncHotReloadTests` | 远端更新当前活动配置时，开启自动热重载调用 `reloadClassified`，关闭时仅发布横幅状态 | 验证与 `PrototypeVPN` 热重载通道联动无断网 |

---

## 2. 集成测试（CloudKit Development 环境）

使用真机 / 模拟器登录测试 Apple ID，针对 CloudKit Development Container 验证：
1. **Zone 初始化与订阅注册**：首次开启自动创建 `LuckyClashSyncZone` 并持久化 `CKSyncEngine.State`。
2. **大文件 `CKAsset` 传输**：导入 4 MB 大型 Clash YAML，验证压缩 + 加密上传与另一端完整还原（字节级一致）。
3. **离线编辑与恢复**：设备 A 飞行模式下新增 2 个配置并删除 1 个配置 → 恢复联网 → 验证自动补传且设备 B 收到完整增量。
4. **口令解锁流程**：设备 A 切换为自定义口令加密 → 设备 B 拉取到加密记录进入 `.needsPassphrase` → 输入错误口令报错 → 输入正确口令成功解密合并。

---

## 3. 跨设备实机验收矩阵（iPhone + Mac）

| 编号 | 场景 | 操作步骤 | 预期结果 |
| --- | --- | --- | --- |
| SYNC-01 | 首次双端合并 | iPhone 有配置 A，Mac 有配置 B，双端先后开启 iCloud 同步 | 两端均出现 A + B，无数据丢失 |
| SYNC-02 | 实时增量同步 | Mac 新增订阅 C 并修改全局 DNS 覆写 | iPhone 在 10 秒内（前台或静默推送唤醒后）自动同步出现 C 与新覆写 |
| SYNC-03 | 活动配置无断网热重载 | iPhone 保持 VPN 连接，Mac 为活动配置追加一条直连规则 | iPhone 同步后自动热重载，VPN 不中断且新规则立即生效 |
| SYNC-04 | 离线双端冲突 | 双端断网同时修改同一配置名称/规则 → 先后联网 | 保留最新主版本 + 自动生成带设备名的冲突副本 + 顶部横幅提示 |
| SYNC-05 | 策略组独立性验证 | 关闭「同步策略组选中节点」，Mac 切日本、iPhone 切新加坡 | 两端节点互不干扰；开启该开关后两端同步切换 |
| SYNC-06 | 退出/切换 iCloud 账号 | 在系统设置退出 iCloud | App 显示未登录提示，本地已有配置完好保留 |

---

## 4. 性能与稳定性基准

- **同步延迟**：常规元数据与中等 YAML（< 500 KB）在正常网络下端到端同步 `< 5 秒`。
- **静默推送内存**：后台唤醒拉取不启动 PacketTunnel，主 App 后台内存增量 `< 15 MB`。
- **配额效率**：500 KB YAML 经 LZFSE 压缩加密后云端占用 `< 120 KB`。
