# Spec：MitM + Rewrite + Script 体系

## 1. 模块与配置语法规格（`.lcmodule` & Surge `.sgmodule` 兼容子集）

为降低用户使用门槛并复用社区既有生态，LuckyClash 模块解析器支持标准 INI 分段格式（兼容主流 `.sgmodule` 常见段落）：

```ini
#!name=示例：自定义地区与接口改写模块
#!desc=演示 URL Rewrite、Header Rewrite、Script 与 MITM 白名单
#!author=LuckyClash
#!version=1.0.0
#!arguments=region:US,enableLog:true
#!arguments-desc=region: 目标地区代码; enableLog: 是否输出调试日志

[Rule]
DOMAIN-SUFFIX,openai.com,AI-Proxy
DOMAIN-SUFFIX,chatgpt.com,AI-Proxy

[URL Rewrite]
^https?://example\.com/old-path https://example.com/new-path 302
^https?://ads\.example\.com/ - reject-200

[Header Rewrite]
http-request ^https?://api\.example\.com/ header-replace Accept-Language "en-US,en;q=0.9"
http-response ^https?://api\.example\.com/ header-del X-Region-Block

[Map Local]
^https?://api\.example\.com/v1/flags data-type=text data="{\"enabled\":true}" status-code=200 header="Content-Type: application/json"

[Script]
config-rewrite = type=http-response,pattern=^https?://api\.example\.com/v1/config,requires-body=1,max-size=1048576,timeout=3,script-path=https://example.com/scripts/rewrite.js,argument=[{"region":"{{{region}}}"}]

[MITM]
hostname = %APPEND% api.example.com, -appleid.apple.com
```

### 1.1 支持的语法特性与限制
- **元数据头**：`#!name`、`#!desc`、`#!version`、`#!author`、`#!arguments`、`#!arguments-desc`（支持 `{{{argName}}}` 模板占位符替换）。
- **`[Rule]`**：合并进 LuckyClash 现有的 `prependRules` 管线（复用 [ClashOverridePipeline.swift](../../LuckyClash/Services/ClashOverridePipeline.swift)）。
- **`[URL Rewrite]`**：支持 `302`、`307`、`reject`、`reject-200`、`reject-img`、`reject-dict`、`reject-array`、`header`（兼容经典写法）。
- **`[Header Rewrite]`**：支持 `http-request` / `http-response` 的 `header-add`、`header-replace`、`header-replace-regex`、`header-del`。
- **`[Map Local]`**：支持内联 `data="..."`（文本/JSON）或模块包内本地资源，自定义 `status-code` 与响应 `header`。
- **`[Script]`**：
  - Phase 1 支持类型：`http-request`、`http-response`、`generic`（手动触发测试）。
  - 参数：`pattern`（正则）、`requires-body`（0/1）、`binary-body-mode`（0/1）、`max-size`（默认 524,288 字节，上限 2,097,152 字节）、`timeout`（默认 3 秒，上限 10 秒）、`script-path`（HTTPS URL 或本地内联脚本）、`argument`。
- **`[MITM]`**：支持 `%APPEND%`、`%INSERT%`、通配符 `*.domain.com`、排除前缀 `-sub.domain.com`；拒绝裸 `*`。

---

## 2. JavaScript 脚本运行时 API 规格（兼容 Surge 常见子集）

运行时基于系统内置 `JavaScriptCore`（单次调用沙箱化，禁止访问本地文件系统与任意系统命令）：

### 2.1 全局对象与属性
- `$request`（`http-request` & `http-response` 可读）：
  - `url: String`, `method: String`, `headers: [String: String]`, `body: String | Uint8Array?`, `id: String`
- `$response`（仅 `http-response` 可读）：
  - `status: Int`, `headers: [String: String]`, `body: String | Uint8Array?`
- `$argument: String`：当前模块/脚本配置的参数字符串。
- `$environment`: `{ "system": "iOS" | "macOS", "app": "LuckyClash", "app-version": "..." }`。

### 2.2 全局函数
- `$done(result?: Object)`：必须调用以结束脚本；
  - `http-request` 支持返回 `{ url?, headers?, body? }` 修改请求，或 `{ response: { status, headers, body } }` 直接短路响应；空 `{}` 表示不修改放行。
  - `http-response` 支持返回 `{ status?, headers?, body? }` 修改响应；空 `{}` 表示不修改放行。
- `console.log(...)`：写入该脚本专属环形日志（受 `AIRedactor` 脱敏保护）。
- `$persistentStore.read(key)` / `$persistentStore.write(value, key)`：按模块命名空间隔离的受控 KV 存储（单模块上限 256 KB）。
- `$httpClient.get/post/put/delete(options, callback)`：经由当前 Clash 代理隧道发起受控子请求（带防自环标记，禁止递归触发自身脚本，超时 ≤ 5s）。
- `$notification.post(title, subtitle, body)`：按用户授权发送本地通知（限频，防刷屏）。

---

## 3. Root CA 证书与 TLS 规格

- **Root CA 参数**：
  - 算法：ECDSA P-256（签发叶证书极快、体积小、iOS/macOS 原生硬件加速）。
  - Subject：`CN = LuckyClash Local CA (<随机 4 字节指纹>)`, `O = LuckyClash`。
  - 有效期：825 天（满足 Apple 对用户信任 CA 及叶证书的合规要求）。
  - 扩展：`BasicConstraints: CA:TRUE, pathlen:0`，`KeyUsage: keyCertSign, cRLSign`。
- **动态叶证书参数**：
  - 按请求 SNI 动态生成，包含准确 `SubjectAltName (DNS:<host>)`，有效期 30 天，不落盘，仅驻留内存 LRU 缓存（最大 64 条）。
- **TLS 版本与 ALPN**：
  - 最低 TLS 1.2，支持 TLS 1.3；支持 HTTP/1.1 与 HTTP/2（ALPN `h2`, `http/1.1`）；WebSocket (`Upgrade: websocket`) 与 `text/event-stream`（SSE，如 ChatGPT 流式输出）默认透传 Body，不阻塞流式输出。
- **跳过上游证书校验（可选）**：仅针对显式开启 `skip-server-cert-verify` 的调试域名生效，默认严格校验上游服务器证书链。

---

## 4. Swift 核心数据模型草案

```swift
struct MitMConfiguration: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var captureTraffic: Bool = false
    var hostnames: [String] = []            // 允许与排除列表（如 "-appleid.apple.com"）
    var autoBypassPinning: Bool = true
    var pinningBypassedHosts: [String] = [] // 自动熔断记录
    var skipServerCertVerify: Bool = false
}

struct RewriteModule: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var description: String
    var version: String?
    var sourceURL: URL?
    var enabled: Bool
    var arguments: [String: String]
    var rawContent: String
    var updatedAt: Date
    var parsedSummary: ParsedSummary
}

struct HTTPTransactionRecord: Identifiable, Codable, Sendable {
    let id: UUID
    let timestamp: Date
    let method: String
    let url: String
    let host: String
    let statusCode: Int?
    let durationMs: Int
    let outbound: String
    let matchedRewrite: String?
    let matchedScript: String?
    let requestHeaders: [String: String]
    let responseHeaders: [String: String]
    let requestBodyPreview: Data?  // 截断上限 64 KB（仅用于 UI 预览）
    let responseBodyPreview: Data? // 截断上限 64 KB
}
```

---

## 5. 边界条件与安全约束

1. **SSE / 流式响应兼容（对 ChatGPT 极其重要）**：当响应 `Content-Type` 包含 `text/event-stream` 或 `Transfer-Encoding: chunked` 且未命中 `requires-body=1` 的脚本时，必须实时逐块流式转发，确保 ChatGPT 打字机流式输出零延迟。
2. **脚本异常与超时兜底**：脚本抛语法错、运行时异常、死循环超时（3s）或未调用 `$done()` 时，自动记录错误日志并**默认放行原始请求/响应**（Fail-Open），不导致用户断网。
3. **热重载联动**：开关模块、修改 MitM `hostname` 或编辑 Rewrite 规则时，通过现有 `reloadClassified` / 控制通道增量下发规则快照，无需重启 VPN 隧道。
4. **AI 调控安全联动**：外部 AI Agent（MCP）不可开启 MitM 总开关或导出 CA 证书，仅允许只读查看模块列表与脱敏脚本日志。

---

## 6. 非目标（Non-Goals）

- 不实现全量 `*` 通配符 MitM（明确禁止，防止破坏银行/系统 App 与耗尽内存）。
- Phase 1 不实现 `cron` 定时任务脚本与 `event`（切网触发）脚本（留待 Phase 2 扩展）。
- 不内置或分发任何绕过 Apple 版权/服务条款的第三方脚本，仅提供通用合规的 MitM/Rewrite/Script 引擎与标准模块导入能力。
