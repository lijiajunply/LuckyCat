# Plan：MitM + Rewrite + Script 体系

## 1. 分阶段实施路线

本方案体量较大，建议拆分为 **4 个渐进式里程碑**，确保每个里程碑都可独立验证、可随时上线或回滚，不拖垮现有核心稳定性：

### Milestone 1：Root CA 证书体系与系统信任闭环（预计 2–3 天）
- 实现 `MitMCertificateStore`（ECDSA P-256 Root CA 生成、`ThisDeviceOnly` Keychain 存储、`.mobileconfig` 生成器）。
- 实现一次性 `127.0.0.1` 本地描述文件下发服务（iOS）与证书导出/引导（macOS）。
- 实现 `SecTrustEvaluateWithError` 实时信任状态检测与「CA 证书管理向导」UI。

### Milestone 2：Go 内核白名单 MitM 拦截与原生 Rewrite（预计 4–5 天）
- 在 `ClashPrototype` 中新增独立可控补丁/模块 `mitm_interceptor`：
  - 基于 Sniffer/SNI 的白名单匹配器（严格拒绝裸 `*`、支持 `-exclude` 与 Pinning 自动熔断）。
  - 动态叶证书签发器（LRU ≤ 64）与 HTTP/1.1 + HTTP/2 拦截管线（含 SSE 零阻塞流式透传与 2 MB Body 上限）。
  - 原生 `URL Rewrite`、`Header Rewrite`、`Map Local` 执行器。
- 重建 `Clash.xcframework` 并通过 Go 侧全量 MitM/SSE/内存单测。

### Milestone 3：`.sgmodule` 解析器、`JavaScriptCore` 脚本引擎与抓包 UI（预计 4–5 天）
- 实现 `ModuleParser`（解析 `.lcmodule` / `.sgmodule`、`{{{arg}}}` 参数替换、自动将 `[Rule]` 注入现有覆写管线）。
- 实现 `JSScriptRuntime`（基于 `JavaScriptCore` 沙箱，支持 `$request`/`$response`/`$done`/`$persistentStore`/`$httpClient`，3s 超时与并发限流，通过桥接接口供隧道按需调用）。
- 实现主 App UI：「MitM 与脚本模块」管理页、模块导入/参数配置/开关、抓包 `HTTPTransactionDetailView`（Header/Body 格式化与敏感头自动脱敏）。

### Milestone 4：Apple Intelligence / ChatGPT 场景引导、内存压测与真机验收（预计 2–3 天）
- 结合现有 `AntiBanTuning` 扩展「Apple Intelligence / ChatGPT 网络辅助」场景向导（自动保护已知强 Pinning Apple 域名、一键绑定纯净出口、查看模块命中日志）。
- 执行 iOS 真机 50 MB 内存压力测试与 `MITM-01..08` 全量验收。

---

## 2. 涉及文件变更清单

### 新增文件
- `ClashPrototype/patches/mitm_interceptor.patch`（及对应 Go 单元测试）— Go 侧白名单 TLS 拦截、叶证书 LRU 缓存、原生 Rewrite 与控制 API
- `LuckyClash/MitM/MitMModels.swift` — `MitMConfiguration`、`RewriteModule`、`HTTPTransactionRecord` 等模型
- `LuckyClash/MitM/MitMCertificateStore.swift` — ECDSA P-256 CA 生成、Keychain `ThisDeviceOnly` 管理、`.mobileconfig` 构建与信任检测
- `LuckyClash/MitM/LocalProfileServer.swift` — iOS 一次性 `127.0.0.1` 描述文件下发服务
- `LuckyClash/MitM/ModuleParser.swift` — `.sgmodule` / `.lcmodule` 解析器与参数渲染
- `LuckyClash/MitM/JSScriptRuntime.swift` — `JavaScriptCore` 沙箱、超时控制与 Surge 兼容 API 子集
- `LuckyClash/MitM/PinningGuard.swift` — 强 Pinning 域名保护列表与自动熔断记录
- `LuckyClash/Widgets/Settings/MitMManagementView.swift` — MitM 总控、CA 向导、模块管理与白名单管理页面
- `LuckyClash/Widgets/Settings/AppleIntelligenceSetupView.swift` — Apple Intelligence 与 ChatGPT 接入助手，按用户选择设置分流
- `LuckyClash/Widgets/Connection/HTTPTransactionDetailView.swift` — 明文 HTTP 请求/响应头与 Body 格式化检查器
- `LuckyClashTests/MitMAndModuleTests.swift` — 证书、模块解析、Rewrite、JS 沙箱与 Pinning 熔断单测

### 修改文件
- `LuckyClash/Services/ClashOverridePipeline.swift` — 将已启用模块的 `[Rule]` 自动合并进最终配置管线
- `LuckyClashPacketTunnel/ClashEngine.swift` — 启动与热重载时同步下发 MitM 白名单、Rewrite 规则、CA 引用与脚本桥接回调
- `LuckyClash/Pages/NetworkPage.swift` — 为已解密请求展示 `MITM` 标记并支持点击查看 `HTTPTransactionDetailView`
- `LuckyClash/Pages/SettingsPage.swift` — 增加「MitM 与脚本模块」入口

---

## 3. 风险与回滚策略

| 风险 | 影响 | 缓解与回滚 |
| --- | --- | --- |
| iOS PacketTunnel 开启 MitM + JS 脚本后触碰 50 MB Jetsam 红线 | 隧道被系统强杀 | 1) 默认关闭 MitM；2) 严格白名单 + 2MB Body 上限 + SSE 透传；3) `JSContext` 并发上限 2 且空闲 30s 销毁；4) 内存压力信号触发时立即清空叶证书缓存与抓包队列 |
| 误对强 Pinning 的 Apple / 银行域名开启 MitM 导致服务不可用 | 关键系统功能报错 | 禁止 `*` 通配符 + 内置高危不可 MitM 保护表 + TLS `bad_certificate` 自动熔断绕过 |
| Go 内核升级时 `mitm_interceptor.patch` 合并冲突 | 维护成本高 | 将 MitM 逻辑收敛为独立 Go package，仅在 Clash 入站/Sniffer 处留极薄的 1~2 处 Hook 点 |
| 第三方不可信脚本存在安全风险或死循环 | 卡顿或隐私泄露 | 沙箱无文件系统权限、3 秒强制超时、`$persistentStore` 隔离、导入第三方模块时弹窗展示其申请的 MitM 域名与脚本清单供用户确认 |
