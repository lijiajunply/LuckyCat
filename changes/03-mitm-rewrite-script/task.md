# Task Checklist：MitM + Rewrite + Script 体系

## Phase 1：Root CA 证书体系与信任向导
- [x] 新增 `LuckyClash/MitM/MitMModels.swift`，定义 `MitMConfiguration`、`RewriteModule`、`ParsedRewriteRule`、`ParsedScriptRule`、`HTTPTransactionRecord`。
- [x] 新增 `LuckyClash/MitM/MitMCertificateStore.swift`：
  - [x] 实现 ECDSA P-256 Root CA 生成（有效期 825 天，含随机指纹）。
  - [x] 私钥以 `ThisDeviceOnly` 存入本机 Keychain，确保不被备份/同步导出。
  - [x] 实现 `.mobileconfig` 描述文件与 `.cer` 导出。
  - [x] 实现基于 `SecTrustEvaluateWithError` 的系统完全信任状态检测。
- [x] 新增 `LuckyClash/MitM/LocalProfileServer.swift`，实现 iOS 一次性 `127.0.0.1` HTTP 服务（60 秒自动关闭）供 Safari 拉取 `.mobileconfig`。
- [x] 新增 `LuckyClash/MitM/PinningGuard.swift`，内置高危域名保护表与 Pinning 失败自动熔断逻辑。

## Phase 2：Go 内核白名单 MitM 与原生 Rewrite
- [x] 在 `ClashPrototype` 设计并实现独立 Go MitM 模块（`mitm_interceptor.patch`）：
  - [x] 白名单域名匹配（支持通配符与 `-exclude`，拒绝裸 `*`，非白名单零开销透传）。
  - [x] 动态叶证书签发器与 LRU 缓存（上限 64 条，响应内存压力释放）。
  - [x] HTTP/1.1 & HTTP/2 拦截、SSE (`text/event-stream`) 零阻塞流式透传与 2 MB Body 上限保护。
  - [x] 原生 `URL Rewrite`、`Header Rewrite`、`Map Local` 执行引擎。
  - [x] 捕获客户端 `bad_certificate` / `unknown_ca` Alert 并回调 Pinning 熔断。
- [x] 编写 Go 侧单元测试并更新 `ClashPrototype/build.sh` 重建 `Clash.xcframework`。
- [x] 在 `LuckyClashPacketTunnel/ClashEngine.swift` 接入 MitM 配置启动下发与热重载增量更新。

## Phase 3：模块解析、`JavaScriptCore` 脚本引擎与 UI
- [x] 新增 `LuckyClash/MitM/ModuleParser.swift`，支持 `.lcmodule` 与 `.sgmodule` 常见段落解析及 `{{{arg}}}` 占位符渲染。
- [x] 更新 `LuckyClash/Services/ClashOverridePipeline.swift`，自动合并启用模块中的 `[Rule]` 段落。
- [x] 新增 `LuckyClash/MitM/JSScriptRuntime.swift`，基于 `JavaScriptCore` 实现沙箱执行、3 秒超时中断、并发限流（≤2）与 Surge 兼容 API（`$request`/`$response`/`$done`/`$persistentStore`/`$httpClient`/`console.log`）。
- [x] 新增 `LuckyClash/Widgets/Settings/MitMManagementView.swift`，实现 CA 向导、MitM 总开关、白名单/熔断管理、模块导入/开关/参数编辑与脚本日志查看。
- [x] 新增 `LuckyClash/Widgets/Connection/HTTPTransactionDetailView.swift`，并在 `NetworkPage.swift` 接入已解密请求的明文头/Body 格式化查看与敏感头自动脱敏。
- [x] 在「设置 → MitM 与脚本模块」中提供独立的 Apple Intelligence 与 ChatGPT 接入助手，由用户选择 ChatGPT 出口节点。

## Phase 4：自动化测试、内存压测与真机验收
- [x] 编写 `LuckyClashTests/MitMAndModuleTests.swift`，覆盖 CA 规范、模块解析、Rewrite、JS 沙箱超时与 Pinning 熔断单测。
- [x] 执行 Go 内核回归、iOS & macOS 全量单测与构建检查。
- [ ] 在 iOS 与 macOS 真机完成 `MITM-01` ~ `MITM-08` 验收（重点验证 SSE 流式输出、Pinning 熔断与 iOS 50 MB 内存压力表现；需真机手动信任 CA 后执行）。
