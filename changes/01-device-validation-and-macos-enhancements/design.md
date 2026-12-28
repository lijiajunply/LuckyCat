# Design：iOS/macOS 真机验收闭环与 macOS 桌面增强

## 1. 背景与目标

当前 LuckyClash 已完成大部分 iOS 对齐 FlClash 的功能与 macOS P0 代码接入，但存在两类核心缺口：
1. **真机验收未闭环**：[Todo.md](../../Todo.md) 与 [LuckyClash-macOS-Validation.md](../../docs/LuckyClash-macOS-Validation.md) 中，iOS 局域网共享（含可选鉴权）、PacketTunnel 切网/按需连接/异常退出取证、macOS System Extension 实机安装与 XPC 控制通道均缺乏真机实测闭环。
2. **macOS 桌面端功能尚未与 iOS 对齐**：[SettingsPage.swift](../../LuckyClash/Pages/SettingsPage.swift) 中通过 `#if !os(macOS)` 隐藏了局域网共享、DNS 排查、网络质量与 NAT(STUN) 检测；菜单栏 [LuckyClashMacApp.swift](../../LuckyClashMac/LuckyClashMacApp.swift) 尚未显示实时上下行网速；缺少登录自启（`SMAppService`）及桌面导入便捷能力（拖放/图片二维码）。

本方案旨在：
- 建立结构化、可复现的 **iOS + macOS 真机验收工具链与报告模板**，并修复真机验收中暴露的底层边界问题。
- 在 macOS 端完整开放 **登录自启**、**菜单栏实时网速**、**局域网共享（支持 TUN 与本地混合代理双模式）**、**DNS 排查** 与 **网络质量/STUN 检测**。

---

## 2. 总体架构

```mermaid
flowchart TB
    subgraph MacApp["LuckyClashMac 主进程 (User Session)"]
        MenuBar["MenuBarExtra<br/>图标 + 实时网速文本<br/>(受控节流 1Hz)"]
        LoginItem["MacLoginItemService<br/>(SMAppService.mainApp)"]
        Settings["SettingsPage (macOS 开放)<br/>局域网共享 / DNS排查 / 网络质量"]
        Services["AppServices & PrototypeVPN"]
        LocalEngine["MacLocalClashEngine<br/>(仅系统代理模式)"]
        Relay["MacControlRelay<br/>(同 PID Unix Socket 中继)"]
    end

    subgraph MacTunnel["LuckyClashMacTunnel (System Extension / root)"]
        XPC["MacControlServer (XPC)<br/>签名 + Team + consoleUID 校验"]
        TunnelCore["ClashEngine + ClashBoxService<br/>(TUN 模式)"]
    end

    subgraph Diagnostics["真机验收与取证闭环"]
        AuditBundle["DiagnosticExportBundle<br/>(OOM/Crash/启动解释/路径切换/日志)"]
        LANProbe["局域网共享验收脚本<br/>(HTTP/SOCKS5/鉴权/热重载)"]
    end

    MenuBar -->|"按需订阅流量速率"| Services
    LoginItem -->|"注册/查询登录项"| Services
    Settings --> Services
    Services -->|"系统代理模式"| LocalEngine
    Services -->|"TUN 模式"| Relay
    Relay <-->|"XPC"| XPC
    XPC <--> TunnelCore
    Services --> AuditBundle
```

---

## 3. 核心业务流程

### 3.1 菜单栏实时网速订阅与低功耗节流流程

为避免关闭主窗口后菜单栏造成不必要的 CPU/IPC 开销，网速显示采用**显式开关 + 按需订阅 + 1Hz 合并刷新**：

```mermaid
sequenceDiagram
    participant User as 用户
    participant MB as MenuBarExtra
    participant Store as NetworkStore
    participant Relay as ClashLiveClient / ControlSocket

    User->>MB: 开启「菜单栏显示网速」
    MB->>Store: acquireTrafficConsumer(id: "menubar")
    alt VPN 已连接
        Store->>Relay: 建立/复用 /traffic 流 (1Hz 采样)
        loop 每秒推送 (仅当变化超过阈值)
            Relay-->>Store: (upBytesPerSec, downBytesPerSec)
            Store-->>MB: 更新格式化紧凑字符串 (如 "↑12K ↓1.4M")
        end
    else VPN 断开或休眠
        Store-->>MB: 立即清空速率，显示纯图标
        Note over Store,Relay: 零轮询、零定时器占用
    end
    User->>MB: 关闭「菜单栏显示网速」
    MB->>Store: releaseTrafficConsumer(id: "menubar")
    Note over Store: 若主窗口也已关闭，则断开控制流
```

### 3.2 macOS 局域网共享双模式路由流程

macOS 存在两种代理运行态：**TUN 模式（System Extension）** 与 **仅本地系统代理模式（`MacLocalClashEngine`）**。局域网共享必须同时兼容两者：

```mermaid
flowchart TD
    Start["用户开启 macOS 局域网共享<br/>(端口 + 可选账密)"] --> CheckMode{"当前运行模式?"}
    CheckMode -->|"TUN 模式<br/>(System Extension)"| ExtPath["通过 XPC → ClashControlSocket<br/>调用 startProxyShare(port, user, pass)"]
    CheckMode -->|"仅系统代理模式<br/>(MacLocalClashEngine)"| LocalPath["直接向主进程内 ClashBoxService<br/>调用 startProxyShare(port, user, pass)"]
    CheckMode -->|"未连接"| IdleWarn["提示先启动连接<br/>或保存偏好待连接后手动开启"]

    ExtPath --> BindCheck{"端口绑定与防火墙状态"}
    LocalPath --> BindCheck
    BindCheck -->|"端口冲突"| Conflict["返回中文冲突提示<br/>建议更换端口"]
    BindCheck -->|"成功"| EnumIP["枚举活跃局域网接口<br/>(en0/Wi-Fi/Ethernet IPv4)"]
    EnumIP --> ShowCard["UI 展示局域网 IP:Port<br/>与一键复制 HTTP/SOCKS 导出命令"]
```

### 3.3 真机验收闭环流程（iOS & macOS）

```mermaid
flowchart LR
    Build["1. 重建 Clash.xcframework<br/>(含 optional_proxy_auth.patch)"] --> Sign["2. 正式签名安装<br/>iOS 真机 / macOS /Applications"]
    Sign --> RunScript["3. 执行自动化探针 + 真机场景矩阵<br/>(切网/休眠/按需/局域网共享/XPC)"]
    RunScript --> Collect["4. 导出本地诊断包<br/>(含 OOM/Crash/启动解释/事件日志)"]
    Collect --> Verdict{"全部门槛通过?"}
    Verdict -->|"否"| Fix["定位根因并修复代码<br/>补充回归单测"] --> Build
    Verdict -->|"是"| SignOff["更新 Todo.md 与 Validation 报告<br/>标记验收完成"]
```

---

## 4. UI 与交互设计

### 4.1 macOS 菜单栏（MenuBarExtra）样式设计

提供 3 种菜单栏显示样式（在「设置 → 外观与桌面」配置）：
1. **仅图标**：`[⚡]`（连接实心 / 断开空心）
2. **图标 + 双行紧凑网速（默认开启可选）**：利用 `NSImage` 离屏绘制等宽双行模板图（适应浅色/深色菜单栏），宽度固定不抖动：
   ```text
   [⚡] ↑ 128K
        ↓ 2.4M
   ```
3. **图标 + 单行总速率**：`[⚡] 2.5M/s`

> **交互细节**：使用固定宽度等宽数字字体（`monospacedDigit`），速率 < 1 KB/s 时显示 `0K` 避免宽度跳动；断开连接时自动隐藏网速文本，仅保留图标。

### 4.2 macOS 设置页新增/开放布局

```text
┌──────────────────────────────────────────────────────────────────┐
│  设置 (macOS)                                                     │
├──────────────────────────────────────────────────────────────────┤
│  通用与桌面 (新增 Section)                                         │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │ 登录时自动启动 LuckyClash                        [  ○/●  ] │  │
│  │ 状态：已在系统设置中允许（或：需前往系统设置 → 登录项批准）     │  │
│  │ 菜单栏显示实时网速                               [  ○/●  ] │  │
│  │ 菜单栏网速样式                       [ 双行紧凑 ▾ ]         │  │
│  └────────────────────────────────────────────────────────────┘  │
│                                                                  │
│  配置与资源                                                       │
│  · ...                                                           │
│  · 局域网共享 (对 macOS 解除隐藏)                                 │
│  · 高级网络                                                       │
│                                                                  │
│  帮助与隐私                                                       │
│  · 网络质量与 NAT (对 macOS 解除隐藏)                             │
│  · DNS 排查 (对 macOS 解除隐藏)                                   │
│  · 本地诊断（新增：一键导出真机验收诊断包）                         │
└──────────────────────────────────────────────────────────────────┘
```

### 4.3 macOS 局域网共享页面增强（`ProxyShareView`）

```text
┌──────────────────────────────────────────────────────────┐
│  局域网共享                                               │
├──────────────────────────────────────────────────────────┤
│  共享代理服务                                   [  ●  ]  │
│  状态：运行中（TUN 模式 / 本地代理模式）                   │
│  端口：[ 7890 ]                                          │
│                                                          │
│  访问凭据（可选）                                         │
│  需要用户名和密码                               [  ●  ]  │
│  用户名：[ lucky ]    密码：[ •••••••• ]                  │
│                                                          │
│  本机局域网地址（点击复制）                                │
│  · Wi-Fi (en0)    192.168.1.25:7890     [复制] [终端命令] │
│  · Ethernet (en5) 10.0.0.12:7890        [复制] [终端命令] │
│                                                          │
│  提示：macOS 如开启应用防火墙，请在系统设置中允许入站连接。 │
└──────────────────────────────────────────────────────────┘
```
*注：「终端命令」按钮可一键复制 `export https_proxy=http://192.168.1.25:7890 http_proxy=... all_proxy=socks5://...`，极大提升开发者体验（对标 Surge Mac 的「复制 Shell 代理命令」）。*

### 4.4 本地诊断页增强（真机验收取证）

在 `DiagnosticsView` 顶部新增「验收取证摘要」卡片与「导出诊断包」按钮：
- 展示：当前设备型号/系统版本、App/内核版本、最近一次 `ClashExplainLastStartup`、OOM/Go Crash 记录数、当前内核内存占用。
- 导出脱敏后的 `.json` / `.txt` 诊断报告，便于归档到真机验收记录中。

---

## 5. 安全与平台边界

1. **登录自启安全**：严格使用 macOS 原生 `ServiceManagement.SMAppService.mainApp`，不写旧式 `~/Library/LaunchAgents` plist；当系统返回 `.requiresApproval` 时，UI 明确引导点击打开 `SMAppService.openSystemSettingsLoginItems()`。
2. **局域网共享安全**：
   - 保持 `optional_proxy_auth.patch` 语义：用户名和密码必须同时为空或同时非空；仅绑定私网/局域网访问过滤。
   - 当 macOS 仅运行系统代理模式且关闭连接时，确保 `stopProxyShare` 同步释放端口，不遗留僵尸监听。
3. **System Extension 防火墙与多用户隔离**：macOS TUN 模式下由 `LuckyClashMacTunnel` 监听共享端口，需在 `Config/macOS/Tunnel.entitlements` 中确认 `com.apple.security.network.server` 权限，且用户注销/切换时随隧道一同销毁。
4. **隐私脱敏**：导出的验收诊断包复用 `AIRedactor` 逻辑，绝不包含订阅 URL Token、节点密钥、代理共享明文密码。
