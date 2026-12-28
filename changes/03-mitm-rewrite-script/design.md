# Design：MitM + Rewrite + Script 体系（含 Apple Intelligence / ChatGPT 场景支持）

## 1. 背景、定位与技术边界说明

### 1.1 目标
补齐 LuckyClash 与 Surge / Shadowrocket 最大的能力差距：在现有 Clash（mihomo）内核架构之上，构建一套**安全、低内存占用、可控白名单**的 **HTTPS MitM 解密 + URL/Header/Body Rewrite + JavaScript 脚本与 Module（兼容 `.sgmodule` 子集）体系**，并重点支撑**中国大陆网络环境下 iPhone 的 Apple Intelligence / ChatGPT 扩展接入与地区流量改写场景**。

### 1.2 针对 Apple Intelligence 接入 ChatGPT 的客观技术边界
为了避免设计脱离实际，本方案明确区分网络层可做与不可做的边界：
1. **硬件/系统级本地资格锁（网络层无法单独绕过）**：国行（`CH/A`）硬件标识或系统本地资格校验文件无法仅靠 VPN/MitM 绕过，需设备本身已具备 Apple Intelligence 入口（如海外版设备在大陆使用，或系统侧已开启资格）。
2. **网络层与协议层可解决的核心问题（本方案重点解决）**：
   - **精准分流与防泄漏**：Apple Intelligence / Siri / ChatGPT 扩展相关域名、Apple 私有云计算（PCC）与 OpenAI API 需强制走纯净非大陆节点，避免 DNS/IPv6/QUIC 泄漏（复用 LuckyClash 现有 `AntiBanTuning` 能力）。
   - **HTTP(S) 改写与脚本干预**：对未启用强 Certificate Pinning 的配置下发与业务接口，通过 MitM + Rewrite / JS Script 修改请求头（如地区/语言头）或响应体（如地区白名单配置、功能开关字段）。
   - **证书固定（Certificate Pinning）自动保护**：Apple PCC 及部分核心系统接口启用了强证书固定，若对其强行 MitM 会直接导致 TLS 握手失败。因此系统必须采用**严格域名白名单（默认空）+ Pinning 自动检测与一键熔断绕过**机制，绝不做全量 HTTPS 解密。

---

## 2. 总体架构

为了在 iOS PacketTunnel **50 MB Jetsam 内存红线**下稳定运行，采用 **「Go 侧零拷贝白名单分流 + 局部 TLS 拦截器 + 系统原生 `JavaScriptCore` 按需脚本执行」** 的混合架构：

```mermaid
flowchart TB
    subgraph Tunnel["PacketTunnel / System Extension (iOS 50MB 红线)"]
        Flow["NEPacketTunnelFlow → PacketFlowBridge"]
        Clash["Clash Core (Routing / DNS / Sniffer / Outbound)"]
        Matcher{"命中 MitM hostname 白名单<br/>且不在排除/熔断列表?"}
        Passthrough["原生透传路径<br/>(零额外内存/零性能损耗)"]

        subgraph MitMCore["MitM 拦截子系统 (仅白名单流量进入)"]
            CertGen["动态叶证书签发器<br/>(本机 Root CA + LRU 缓存 ≤64)"]
            HTTPParser["HTTP/1.1 & HTTP/2 编解码<br/>(Body 上限 2MB 保护)"]
            Rewrite["原生 Rewrite 引擎<br/>(URL / Header / Reject / MapLocal)"]
            JSBridge["Script Bridge (Swift JavaScriptCore)<br/>受控超时 3s · 内存上限 · 并发限流"]
            PinGuard["Pinning 熔断守卫<br/>(检测 bad_certificate/unknown_ca)"]
        end
    end

    subgraph MainApp["LuckyClash 主 App (iOS / macOS)"]
        CAMgr["CA 证书管理与系统信任检测<br/>(Keychain 私钥 + 127.0.0.1 .mobileconfig 下发)"]
        ModMgr["Module 模块管理器<br/>(.lcmodule / .sgmodule 解析与开关)"]
        Inspector["HTTP 抓包检查器<br/>(Request/Response Headers & Body 查看)"]
        Preset["场景预设：Apple Intelligence / ChatGPT 助手"]
    end

    Flow --> Clash --> Matcher
    Matcher -->|"否 (99% 流量)"| Passthrough
    Matcher -->|"是"| CertGen --> HTTPParser
    CertGen -.->|"客户端拒绝证书"| PinGuard
    HTTPParser --> Rewrite --> JSBridge
    JSBridge -->|"经 Clash Outbound 发往上游"| Clash
    HTTPParser -.->|"摘要/抓包流 (仅开启抓包时)"| Inspector
    CAMgr -->|"共享 CA 证书 (仅通过受控 Keychain/通道)"| CertGen
    ModMgr -->|"编译为统一规则快照"| Rewrite
```

---

## 3. 核心业务流程

### 3.1 CA 证书生成与 iOS 系统信任闭环流程

```mermaid
sequenceDiagram
    participant User as 用户
    participant App as LuckyClash 主 App
    participant KC as 本机 Keychain
    participant Safari as Safari / iOS 系统设置

    User->>App: 点击「生成本地 Root CA」
    App->>App: 生成 ECDSA P-256 Root CA (有效期 825 天, 含唯一设备标识)
    App->>KC: 保存 CA 私钥 (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    Note over KC: 严格 ThisDeviceOnly，绝不进入 iCloud 同步

    User->>App: 点击「安装描述文件」
    App->>App: 启动临时 127.0.0.1 HTTP 服务 (60s 自动关闭) 提供 .mobileconfig
    App->>Safari: 打开 http://127.0.0.1:<port>/ca.mobileconfig
    Safari-->>User: 系统弹窗「已下载描述文件」
    User->>Safari: 步骤 1：设置 → 通用 → VPN 与设备管理 → 安装
    User->>Safari: 步骤 2：设置 → 通用 → 关于本机 → 证书信任设置 → 开启完全信任

    User->>App: 返回 App（自动或手动点击「检测信任状态」）
    App->>App: 使用自签叶证书调用 SecTrustEvaluateWithError 校验
    alt 已完全信任
        App-->>User: 显示绿色「证书已受信任」，解锁 MitM 总开关
    else 未完成信任
        App-->>User: 明确高亮缺失的步骤 1 或步骤 2
    end
```

### 3.2 单次 MitM 请求处理与脚本执行流程

```mermaid
flowchart TD
    TLS["拦截目标域名的 TLS ClientHello<br/>(提取 SNI)"] --> CheckPin{"是否在 Pinning 排除名单?"}
    CheckPin -->|"是"| DirectTunnel["降级为原生 TCP 透传"]
    CheckPin -->|"否"| SignLeaf["从 LRU 缓存取/签发该域名叶证书<br/>完成客户端 TLS 握手"]

    SignLeaf -->|"TLS Alert: bad_certificate / unknown_ca"| RecordPin["记录疑似 Pinning 告警<br/>连续 2 次自动建议/加入排除名单"]
    SignLeaf -->|"握手成功"| ReadReq["读取 HTTP Request (上限 2MB)"]

    ReadReq --> URLRw["1. 执行 URL Rewrite<br/>(302 / 307 / reject / reject-200 / map-local)"]
    URLRw -->|"命中短路动作"| ReturnDirect["直接构造响应写回客户端"]
    URLRw -->|"继续"| HdrRwReq["2. 执行 Request Header Rewrite"]
    HdrRwReq --> ScriptReq{"命中 http-request Script?"}
    ScriptReq -->|"是"| RunReqJS["JavaScriptCore 执行 (超时 3s)<br/>可改写 url/headers/body 或直接返回 response"]
    ScriptReq -->|"否"| DialUp["通过 Clash 原有路由规则拨号上游服务器"]
    RunReqJS -->|"脚本直接返回 response"| ReturnDirect
    RunReqJS -->|"脚本放行/修改"| DialUp

    DialUp --> ReadResp["读取上游 HTTP Response"]
    ReadResp --> HdrRwResp["3. 执行 Response Header Rewrite"]
    HdrRwResp --> ScriptResp{"命中 http-response Script?"}
    ScriptResp -->|"是"| RunRespJS["JavaScriptCore 执行 (超时 3s)<br/>改写 status/headers/body"]
    ScriptResp -->|"否"| WriteClient["写回客户端 & 按需推送抓包记录"]
    RunRespJS --> WriteClient
```

---

## 4. UI 与交互设计

### 4.1 「抓包与改写（MitM & 模块）」主页面

在「设置」与「网络日志」页提供清晰入口，避免普通用户误触，同时让进阶用户一触即达：

```text
┌──────────────────────────────────────────────────────────┐
│  MitM 与脚本模块                                          │
├──────────────────────────────────────────────────────────┤
│  状态与开关                                               │
│  ┌────────────────────────────────────────────────────┐  │
│  │ 🔐 Root CA：LuckyClash CA (2026) · 已受系统信任 ✅  │  │
│  │    MitM 解密引擎                         [  ●  ]   │  │
│  │    HTTP 抓包记录（查看明文头与内容）      [  ○  ]   │  │
│  └────────────────────────────────────────────────────┘  │
│                                                          │
│  证书与域名                                               │
│  · CA 证书管理与信任向导                           >      │
│  · MitM 生效域名 (12 个，已自动排除 2 个 Pinning)   >      │
│                                                          │
│  模块与规则（兼容 .sgmodule）                              │
│  · [+ 从 URL / 文件导入模块]                              │
│  ┌────────────────────────────────────────────────────┐  │
│  │ [●] Apple Intelligence 地区与 ChatGPT 辅助   v1.2  │  │
│  │     3 条分流规则 · 2 条改写 · 1 个脚本  [参数] [更新]│  │
│  ├────────────────────────────────────────────────────┤  │
│  │ [○] 自定义 API Mock 调试模块                 本地   │  │
│  │     1 条 Map Local · 1 条 Header 改写              │  │
│  └────────────────────────────────────────────────────┘  │
│                                                          │
│  自定义 Rewrite 与脚本                                    │
│  · URL / Header Rewrite 规则 (4 条)                >      │
│  · 脚本编辑器与执行日志                             >      │
└──────────────────────────────────────────────────────────┘
```

### 4.2 网络页新增「HTTP 抓包」详情视图（对标 Surge / 小火箭）

当开启「HTTP 抓包记录」且命中 MitM 域名时，在 [NetworkPage.swift](../../LuckyClash/Pages/NetworkPage.swift) 的请求列表中对已解密请求打上 `MITM` 徽章，点击进入新版 `HTTPTransactionDetailView`：

```text
┌──────────────────────────────────────────────────────────┐
│  POST  https://api.example.com/v1/config        200 OK   │
│  命中：代理 → US-01 · 耗时 142ms · 模块：AI 辅助已改写     │
├──────────────────────────────────────────────────────────┤
│  [ 概览 ]  [ 请求 (Req) ]  [ 响应 (Resp) ]  [ 脚本日志 ]  │
├──────────────────────────────────────────────────────────┤
│  Headers (12)                                   [复制]   │
│  Host: api.example.com                                   │
│  Accept-Language: en-US,en;q=0.9  (已由 Rewrite 改写)     │
│  Authorization: Bearer sk-••••••  (已自动脱敏，点击显隐)  │
│                                                          │
│  Body (JSON · 1.4 KB)                  [格式化] [复制]   │
│  {                                                       │
│    "region": "US",                                       │
│    "chatgpt_extension_enabled": true                     │
│  }                                                       │
└──────────────────────────────────────────────────────────┘
```

### 4.3 「Apple Intelligence / ChatGPT 接入助手」配置引导卡片

结合现有「AI 风控检测与调优」（[BanRiskAuditView.swift](../../LuckyClash/Widgets/Connection/BanRiskAuditView.swift)）扩展场景化向导，把复杂的网络前置条件透明化：
1. **第 1 步（分流与防泄漏）**：一键绑定 Apple Intelligence / Siri / OpenAI 相关域名到指定纯净静态节点，开启防 DNS/IPv6 泄漏与阻断 QUIC。
2. **第 2 步（CA 与安全白名单）**：展示 CA 信任状态，自动将已知强 Pinning 的 Apple 核心域名锁定在「禁止 MitM 保护列表」中，防止破坏系统服务。
3. **第 3 步（导入/启用模块）**：支持用户自行导入/维护 `.sgmodule` / `.lcmodule` 改写模块，实时展示模块命中次数与脚本日志，便于排障。

---

## 5. 安全与内存红线设计

1. **私钥绝对不出设备**：CA 私钥使用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 存入本机 Keychain，**禁止**被 `ProfileBackup`、`BackupWebDAV`、`iCloud Sync` 或 `DiagnosticReportBuilder` 导出。
2. **严格白名单 + 防 Pinning 熔断**：
   - 严禁配置 `*` 全局 MitM（UI 校验直接拒绝纯通配符 `*`，要求至少指定二级/三级域名或显式后缀）。
   - 内置不可 MitM 的高危安全域名保护表（网银/支付/Apple ID 认证/iCloud 核心登录等），并支持 Pinning 失败自动熔断。
3. **iOS 50 MB 内存保护**：
   - MitM 仅对白名单域名生效，非白名单零内存开销。
   - HTTP Body 缓存硬上限 `2 MB`（流式大文件、视频、SSE 长流式响应默认跳过 Body 缓存，除非脚本显式声明 `requires-body=1` 且满足大小限制）。
   - `JavaScriptCore` 上下文采用短生命周期池（最多 2 个并发 `JSContext`，单次执行超时 3 秒，空闲 30 秒自动释放并触发 GC）。
   - 抓包记录仅保留在主 App 内存环形缓冲区（默认最近 100 条），扩展侧不囤积历史 Body。
