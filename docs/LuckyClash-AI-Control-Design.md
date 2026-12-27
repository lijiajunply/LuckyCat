# LuckyClash AI 调控技术方案（Phase 1：统一控制内核 + macOS MCP）

日期：2026-12-27  
状态：设计稿（待确认后进入 Phase 1 实施）  
目标：构建跨平台共享的 `AIControlService` 控制内核，优先打通 **macOS 外部 AI Agent（MCP）调控链路**，同时为 **iOS / macOS App Intents** 与后续 **双端内置 AI 助手** 预留统一接口。

---

## 1. 设计原则与安全边界

1. **绝不穿透现有 System Extension 边界**
   - `LuckyClashMacTunnel` 的 [MacControlServer.swift](../LuckyClashMacTunnel/MacControlServer.swift) 校验代码签名与 `consoleUID`，[MacControlRelay.swift](../LuckyClashMac/MacControlRelay.swift) 仅允许同 PID 进程访问。
   - 外部 AI Agent **只能连接 `LuckyClashMac` 主 App 暴露的受控接口**，由主 App 经 `AIControlService` 校验权限、脱敏、审计后，再调用 [PrototypeVPN.swift](../LuckyClash/Services/PrototypeVPN.swift) / [ClashLiveClient.swift](../LuckyClash/Services/ClashLiveClient.swift)。
2. **默认关闭、最小权限、可审计、可回滚**
   - AI 外部调控服务在设置中默认关闭，开启后仅限当前登录用户访问（Unix Domain Socket `0600` + `LOCAL_PEERUID` 校验 + Bearer Token）。
   - 所有能力按 **L0（只读）/ L1（可逆运行时）/ L2（持久配置与高危）** 分级，L2 强制弹出原生确认卡片并保留变更前快照。
3. **跨平台共享控制内核**
   - 所有 Tool 的输入/输出 Schema、参数校验、脱敏逻辑、快照回滚与审计日志放在共享代码目录，macOS MCP、双端 App Intents、未来的内置 AI 助手共用同一套实现。

---

## 2. 总体架构

```mermaid
flowchart LR
    Agent["外部 AI Agent<br/>(Claude Code / Cursor / Codex / Antigravity)"]
    Bridge["luckyclash-mcp<br/>(轻量 stdio MCP 桥接)"]
    IPC["MacAIControlServer<br/>(Unix Socket 0600 + Token + UID 校验)"]
    Intents["App Intents<br/>(iOS & macOS Siri / Shortcuts)"]
    Service["AIControlService (Shared, @MainActor)<br/>Tool Registry · Policy · Redactor · Snapshot · Audit"]
    Core["PrototypeVPN · ClashLiveClient · NetworkStore<br/>OutboundIPDetection · ServiceAvailability"]
    Tunnel["PacketTunnel / SystemExtension<br/>(现有签名与 XPC 隔离不变)"]

    Agent <-->|"JSON-RPC 2.0 (stdio)"| Bridge
    Bridge <-->|"NDJSON / JSON-RPC (Unix Socket)"| IPC
    IPC --> Service
    Intents --> Service
    Service --> Core
    Core --> Tunnel
```

---

## 3. 模块与目录规划

### 3.1 共享控制内核（`LuckyClash` + `LuckyClashMac` 双端编译）

新增目录 `LuckyClash/AIControl/`：

| 文件 | 职责 |
| --- | --- |
| `AIControlModels.swift` | `AIToolRiskLevel`（L0/L1/L2）、`AIControlRequest`、`AIControlResponse`、`AIControlError`、`AIControlSource`（`.mcp` / `.intent` / `.inApp`） |
| `AIControlPolicy.swift` | 权限策略配置（默认 L0 自动放行、L1 可选自动/确认、L2 强制确认）、Tool 白名单/禁用开关 |
| `AIRedactor.swift` | 敏感信息脱敏（剥离订阅 URL token、节点凭据、代理共享账密、备份密码；可选域名/日志脱敏与条数截断） |
| `AIControlSnapshot.swift` | L1/L2 变更前状态快照（分流模式、策略组选中项、活动配置 ID、`ConfigurationOverrides`）及 `rollback()` 能力 |
| `AIControlAuditLog.swift` | 本地环形审计日志（持久化至 `Application Support`，支持按时间查看、导出与一键清空） |
| `AIControlService.swift` | 核心调度器：串行化调用 `PrototypeVPN`，统一执行 L0/L1/L2 工具，触发 L2 确认回调 |
| `AIControlTools.swift` | 各 Tool 的 JSON Schema 定义与参数解析/执行路由 |

### 3.2 macOS 本地受控服务端（仅 `LuckyClashMac`）

新增目录 `LuckyClashMac/AIControl/`：

| 文件 | 职责 |
| --- | --- |
| `MacAIControlServer.swift` | 监听用户私有 Unix Domain Socket（`~/Library/Application Support/com.luckyfish.LuckyClashMac/ai-control.sock`，目录 `0700`，Socket `0600`），校验 `LOCAL_PEERUID == getuid()` + Bearer Token |
| `MacAIControlAuth.swift` | 生成/轮换 32 字节随机 Token 并存入 macOS Keychain；同时支持一键复制 MCP 客户端配置 JSON |
| `MacAIControlSettingsView.swift` | 设置页与侧栏入口：总开关、L1 自动放行开关、脱敏级别、Token 管理、一键复制 Claude/Cursor 配置、审计日志查看、手动回滚按钮 |
| `MacAIConfirmationPresenter.swift` | L2 操作原生确认弹窗（展示 Tool 名称、变更 Diff、来源进程信息，支持“允许本次”/“拒绝”，超时 60s 自动拒绝） |

并在 [AppServices.swift](../LuckyClashMac/AppServices.swift) 生命周期中托管 `MacAIControlServer` 的启停（App 退出时关闭 Socket 并清理连接）。

### 3.3 `luckyclash-mcp` 桥接程序（独立可执行文件）

新增轻量 Swift Package（或 Xcode Command Line Tool Target）`LuckyClashMCP/`：
- **零外部运行时依赖**：纯 Swift 实现（不依赖 Node/Python），可直接打包进 `LuckyClash.app/Contents/MacOS/luckyclash-mcp` 或单独安装。
- **协议转换**：
  - 标准输入/输出（`stdin`/`stdout`）实现 MCP 协议（`initialize`、`tools/list`、`tools/call`、`ping`）。
  - 通过 Unix Domain Socket 连接正在运行的 `LuckyClashMac` 主 App，转发请求并返回结构化结果。
  - 若主 App 未启动或未开启 AI 调控开关，返回明确的可读错误提示（如 `LuckyClashMac 未运行或未在设置中开启 AI 外部调控`）。
- **鉴权方式**：通过环境变量 `LUCKYCLASH_MCP_TOKEN` 或读取当前用户授权的 Token 文件（`0600`）向主 App 鉴权。

---

## 4. MCP Tool 清单与 Schema 设计

### 4.1 L0 只读观测工具（默认放行）

| Tool 名称 | 参数 | 返回核心字段 | 底层对应 |
| --- | --- | --- | --- |
| `get_vpn_status` | 无 | `status`, `isActive`, `mode`, `activeProfile`, `traffic`, `memoryBytes`, `uptime` | `PrototypeVPN` + `NetworkStore` |
| `list_profiles` | 无 | `profiles: [{id, name, isSelected, engine, updatedAt, nodeCount}]`（脱敏订阅 URL） | `PrototypeVPN.library` |
| `list_strategy_groups` | `profileId?` | `groups: [{name, type, selected, fixed, liveNow, members, delays}]` | `PrototypeVPN.liveGroups` + `latencyDelays` |
| `get_active_connections` | `hostFilter?`, `limit?`（默认 50，上限 200） | `connections: [{id, host, destinationPort, rule, outbound, upload, download, process}]` | `NetworkStore.connections` |
| `get_closed_requests` | `hostFilter?`, `limit?`（默认 50） | `requests: [{host, rule, outbound, upload, download, closedAt}]` | `NetworkStore.requests` |
| `get_recent_logs` | `level?`, `keyword?`, `limit?`（默认 80，上限 300） | `logs: [{time, level, payload}]`（经 `AIRedactor` 脱敏） | `NetworkStore.logs` |
| `query_rules` | `hitsOnly?`, `offset?`, `limit?` | `total`, `rules: [{type, payload, proxy, hits}]` | `ClashLiveClient.rules(...)` |
| `diagnose_dns` | `domain`, `recordType?`（`A`/`AAAA`） | `domain`, `recordType`, `answers`, `raw` | `ClashLiveClient.diagnoseDNS(...)` |
| `check_outbound_ip` | 无 | `ip`, `countryCode`, `asn`, `org`, `kind` | `OutboundIPDetection.lookup()` |
| `check_service_availability` | `targets?` | `results: [{target, reachable, latencyMs, summary}]` | `ServiceAvailability.check(...)` |
| `test_node_latency` | `groupName?`, `nodeNames?`, `testUrl?` | `delays: {nodeName: delayMs}`, `fastestNode` | `PrototypeVPN.testLatency(...)` |
| `get_overrides` | `profileId?` | 当前 `ConfigurationOverrides` 结构化 JSON（全局或指定配置） | `ConfigurationOverrides` |

### 4.2 L1 可逆运行时调控（支持配置“自动执行”或“需确认”）

| Tool 名称 | 参数 | 行为 | 快照回滚 |
| --- | --- | --- | --- |
| `connect_vpn` | `profileId?` | 可选切换配置并连接 VPN，等待进入 `.connected` 或超时返回原因 | 支持断开 |
| `disconnect_vpn` | 无 | 断开当前 VPN 连接并等待状态确认 | 支持重连 |
| `set_traffic_mode` | `mode`: `"rule" \| "global" \| "direct"` | 热切换分流模式 | 记录旧 `mode` |
| `select_group_member` | `group`, `member`, `profileId?` | 切换策略组节点并持久化，等待 `routeChangesInFlight == 0` | 记录旧 `member` |
| `unfix_group` | `group`, `profileId?` | 解除自动测速组的手动固定 | 记录旧 `fixed` |
| `switch_profile` | `profileId` | 切换活动配置（连接中则触发热重载） | 记录旧 `profileId` |
| `flush_dns_cache` | `fakeIP`: `bool` | 清理 DNS 或 Fake-IP 缓存 | 无需回滚 |
| `close_connections` | `connectionId?`（为空则关闭全部） | 关闭指定或全部活跃连接 | 无需回滚 |
| `update_subscription` | `profileId?` | 更新指定或当前活动配置的订阅 | 沿用现有失败回退 |
| `rollback_last_ai_change` | `snapshotId?` | 回滚最近一次（或指定）AI 变更快照 | 幂等 |

### 4.3 L2 持久配置变更（强制弹窗确认 + 展示 Diff）

| Tool 名称 | 参数 | 行为 | 确认内容 |
| --- | --- | --- | --- |
| `update_overrides` | `profileId?`, `addPrependRules?`, `removePrependRules?`, `addAppendRules?`, `removeAppendRules?`, `dnsMode?`, `sniffer?`, `logLevel?` | 增量修改 `ConfigurationOverrides` 并触发热重载 | 弹窗展示新增/删除的具体规则与字段 Diff |

> 首期**不开放** `import_profile`、`remove_profile`、原始 YAML 全文覆盖和 `startProxyShare`，降低误操作与安全面。

---

## 5. 关键机制细节

### 5.1 并发与状态机协调
- `AIControlService` 所有变更类操作在 `@MainActor` 串行队列执行。
- 执行前检查 `vpn.busy` 与 `vpn.switchingProfile`：若 UI 正在操作，等待短暂窗口（最多 3 秒）或直接返回 `AIControlError.busy("应用正在执行其他操作，请稍后重试")`。
- 路由切换类操作（`set_traffic_mode`、`select_group_member`、`switch_profile`）复用与 [VPNIntents.swift](../LuckyClash/Intents/VPNIntents.swift) 相同的完成等待逻辑（等待 `routeChangesInFlight == 0` 并回传 `vpn.message` 错误）。

### 5.2 脱敏规则（`AIRedactor`）
- **始终脱敏（不可关闭）**：
  - 订阅 URL 仅返回 `scheme://host/...`（隐藏 path 中的 token 与 query 参数）。
  - 节点配置中的密码、UUID、私钥、WebDAV 凭据、代理共享密码绝不进入任何 Tool 返回体。
- **可选脱敏（设置中可切换）**：
  - 严格模式：隐藏活跃连接与日志中的具体进程路径和局域网源 IP，仅保留目标域名、匹配规则与出站节点。

### 5.3 客户端接入配置示例

开启后，在设置页提供「一键复制 MCP 配置」，用户可直接贴入 Claude Code / Cursor / Antigravity：

```json
{
  "mcpServers": {
    "luckyclash": {
      "command": "/Applications/LuckyClash.app/Contents/MacOS/luckyclash-mcp",
      "env": {
        "LUCKYCLASH_MCP_TOKEN": "<从 LuckyClash 设置页生成的 Token>"
      }
    }
  }
}
```

---

## 6. iOS 前向兼容设计

虽然 Phase 1 优先落地 macOS MCP，但共享内核设计直接服务于 iOS：
1. `LuckyClash/AIControl/` 无任何 AppKit 依赖，iOS 目标可直接编译。
2. Phase 1 顺手将 [VPNIntents.swift](../LuckyClash/Intents/VPNIntents.swift) 去掉 `#if !os(macOS)` 限制并改为调用 `AIControlService`，使 **iOS 与 macOS 的 Siri / Apple Intelligence / 快捷指令** 共享同一套逻辑、审计与快照。
3. 后续做 Phase 2（App 内置 AI 助手）时，iOS 与 macOS 只需将 `AIControlTools` 的 JSON Schema 直接映射为 OpenAI / Anthropic / Gemini 的 `tools` 参数即可，无需重写任何业务适配代码。

---

## 7. 实施拆分与验收清单

| 阶段 | 交付内容 | 验收标准 |
| --- | --- | --- |
| **Step 1：共享内核** | `LuckyClash/AIControl/*`（Models / Policy / Redactor / Snapshot / AuditLog / Service / Tools） | `LuckyClashMacTests` 与 `LuckyClashTests` 单元测试覆盖：权限拦截、脱敏规则、L1/L2 快照回滚、并发冲突 |
| **Step 2：macOS IPC + UI** | `MacAIControlServer`、`MacAIControlAuth`、`MacAIControlSettingsView`、`MacAIConfirmationPresenter`、接入 `AppServices` | 默认关闭；开启后 Socket 权限为 `0600`；错误 Token / 非法 JSON 被拒绝；L2 弹出确认框且超时自动拒绝 |
| **Step 3：MCP 桥接** | `LuckyClashMCP`（stdio JSON-RPC 2.0 桥接可执行文件） | 使用 MCP Inspector 或 Claude Code / Cursor 实测完成：`get_vpn_status` → `test_node_latency` → `select_group_member` → `update_overrides`（弹窗确认）→ `rollback_last_ai_change` |
| **Step 4：双端 App Intents 对齐** | 扩展 `VPNIntents.swift` 支持 macOS 并接入 `AIControlService` | iOS 与 macOS 构建通过，快捷指令可执行状态查询与节点/模式切换 |
