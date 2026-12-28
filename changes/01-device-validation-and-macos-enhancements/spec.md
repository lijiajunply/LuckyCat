# Spec：iOS/macOS 真机验收闭环与 macOS 桌面增强

## 1. 功能规格

### 1.1 macOS 登录自启（`MacLoginItemService`）
- **API**：使用 `ServiceManagement.SMAppService.mainApp`（最低系统 macOS 15.0 完全支持）。
- **状态模型**：
  ```swift
  enum LoginItemStatus: Equatable, Sendable {
      case enabled
      case notRegistered
      case requiresApproval
      case notFound
      case failed(String)
  }
  ```
- **行为要求**：
  - 每次打开「设置」页或从后台回到前台时刷新真实状态，避免用户在系统设置中手动关闭后 App 显示不一致。
  - 开启失败或进入 `requiresApproval` 时，提供「前往系统设置 → 登录项」按钮调用 `SMAppService.openSystemSettingsLoginItems()`。
  - 单元测试通过 `LoginItemDriver` 协议注入替身实现，不触碰真实系统登录项。

### 1.2 macOS 菜单栏实时网速
- **偏好键**：
  - `macMenuBarShowSpeed: Bool`（默认 `false`）
  - `macMenuBarSpeedStyle: String`（`"stacked"` 双行紧凑 / `"inline"` 单行总速率，默认 `"stacked"`）
- **渲染规格**：
  - 订阅机制：扩展 `NetworkStore` 的消费者引用计数（如 `setTrafficMonitorEnabled(owner: String, enabled: Bool)`），使菜单栏与主窗口互不干扰。
  - 格式化规则：
    - `< 1024 B/s` → `0K`（或 `<1K`）
    - `1 KB/s ..< 1 MB/s` → 整数 `K`（如 `512K`）
    - `1 MB/s ..< 100 MB/s` → 一位小数 `M`（如 `2.4M`）
    - `>= 100 MB/s` → 整数 `M`（如 `128M`）
  - 双行图标使用 `NSImage(size:flipped:drawingHandler:)` 生成 `isTemplate = true` 的矢量/文本合成图（高 22pt，宽 48pt），自动适配浅色/深色菜单栏与 Retina 屏幕。
  - 断开连接或睡眠后立即回退为纯图标并释放流订阅。

### 1.3 macOS 局域网共享与复制终端命令
- **解除平台限制**：移除 [SettingsPage.swift](../../LuckyClash/Pages/SettingsPage.swift) 中 `ProxyShareView` 的 `#if !os(macOS)` 限制。
- **双模式支持**：
  - TUN 模式：通过 `PrototypeVPN.live`（经 `MacControlRelay` → XPC → `LuckyClashMacTunnel`）调用 `startProxyShare` / `stopProxyShare` / `getProxyShareStatus`。
  - 本地代理模式：直接通过 `MacLocalClashEngine` 暴露的控制通道调用相同 SDK API。
- **本机局域网 IP 枚举**：
  - 使用 `getifaddrs` 枚举 `AF_INET` 且 `IFF_UP | IFF_RUNNING` 且非 `IFF_LOOPBACK` 的物理接口（优先 `en0`、`en1`...，过滤 `utun*`、`lo*`、`bridge*`、`awdl*`、`llw*`）。
- **复制 Shell 代理命令**：
  - 无鉴权：
    ```sh
    export https_proxy=http://<ip>:<port> http_proxy=http://<ip>:<port> all_proxy=socks5://<ip>:<port>
    ```
  - 开启鉴权（用户名/密码进行 URL 百分号编码，仅在用户主动点击复制时生成，不写入日志）：
    ```sh
    export https_proxy=http://<user>:<pass>@<ip>:<port> http_proxy=http://<user>:<pass>@<ip>:<port> all_proxy=socks5://<user>:<pass>@<ip>:<port>
    ```

### 1.4 开放 macOS 已有诊断工具
- 移除 [SettingsPage.swift](../../LuckyClash/Pages/SettingsPage.swift) 中 `NetworkQualityView` 与 `DNSDiagnosticsView` 的 `#if !os(macOS)` 限制。
- 审查并适配两视图中的 UIKit 专属修饰符（如 `.keyboardType`、`.navigationBarTitleDisplayMode`），统一使用 `PlatformView.swift` 中的跨平台扩展。
- 确认 `ClashNetworkQualityTest`、`ClashSTUNTest`、`ClashAPIClient.queryDNS` / `explainDNS` 在 macOS `Clash.xcframework` slice 中符号完整且可正常执行。

### 1.5 真机验收取证与导出增强
- 新增 `DiagnosticReportBuilder`：聚合系统版本、App/内核版本、启动解释、内存/OOM 证据、最近 200 条脱敏 `DiagnosticLog`、网络路径变更历史，输出 UTF-8 Markdown/JSON 文件。
- 严格遵守脱敏规则：剥离订阅 URL 参数、节点密码、局域网共享凭据。

---

## 2. 接口与配置变更清单

### 2.1 Entitlements 核查
- `Config/macOS/App.entitlements`：确认包含 `com.apple.security.network.client` 与 `com.apple.security.network.server`（本地代理模式局域网共享需要入站监听）。
- `Config/macOS/Tunnel.entitlements`：确认包含 `com.apple.security.network.server`（TUN 模式局域网共享需要入站监听）。

### 2.2 真机验收必检标准（Exit Criteria）

#### iOS 真机验收标准
1. **局域网共享（含可选鉴权）**：按 [LuckyClash-Proxy-Share-Validation.md](../../docs/LuckyClash-Proxy-Share-Validation.md) 全部步骤通过（无鉴权/有鉴权、HTTP/SOCKS5、端口冲突、热重载保留、锁屏唤醒、Wi-Fi 切换、反复开关鉴权）。
2. **切网与生命周期**：Wi-Fi ↔ 5G 切换、飞行模式恢复、锁屏 30 分钟唤醒后无连接假死；出口 IP 与延迟测试正常恢复。
3. **按需连接（On-Demand）**：配置信任 Wi-Fi SSID 后，接入该 Wi-Fi 自动断开，切回蜂窝或其他 Wi-Fi 自动重连。
4. **内存与崩溃取证**：加载大型规则集（≥ 50,000 条规则）持续浏览与测速，PacketTunnel 峰值内存受控（不触发 50 MB Jetsam 崩溃），`ClashExplainLastStartup` 与内存压力记录可正常读取。

#### macOS 实机验收标准
1. **System Extension 安装与授权**：在 `/Applications` 下运行，覆盖首次安装、用户拒绝后重试、系统设置允许、升级替换、正常退出不卸载。
2. **XPC 与多用户隔离**：验证同 Team 签名校验、未授权客户端拒绝、注销/快速用户切换后会话终止与私有目录清理。
3. **TUN 与系统代理双模式**：验证 IPv4/IPv6、TCP/UDP、DNS 解析、热重载与节点切换、断开后系统代理/路由完整恢复。
4. **新增桌面能力**：登录自启、菜单栏网速（双行/单行/断开归零）、macOS 局域网共享（局域网另一设备 `curl` 验证）、DNS 排查与网络质量/STUN 实测通过。

---

## 3. 边界条件与降级策略

- **macOS 应用防火墙拦截局域网共享**：在 UI 中展示清晰提示与「打开系统网络设置」入口，不尝试绕过系统防火墙。
- **双模式切换时局域网共享状态**：用户从 TUN 模式切换为仅系统代理模式（或反之）时，若先前开启了局域网共享，自动在新引擎上重建共享或弹出明确提示要求确认，避免静默失效。
- **Intel Mac 实机缺失**：如验收环境仅具备 Apple Silicon 实机，必须在验收报告中明确标记 `x86_64` 为「构建与架构检查通过，实机运行待验证」，不得模糊标注为已通过。

---

## 4. 非目标（Non-Goals）

- 不在本方案中引入第三方自动更新框架（如 Sparkle）。
- 不在本方案中实现 macOS 局域网网关/DHCP 服务器模式。
- 不在本方案中修改 iOS 48 MiB 内存红线架构。
