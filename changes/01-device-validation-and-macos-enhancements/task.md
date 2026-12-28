# Task Checklist：iOS/macOS 真机验收闭环与 macOS 桌面增强

## Phase 1：macOS 桌面增强功能开发
- [x] 新增 `LuckyClashMac/MacLoginItemService.swift`，基于 `SMAppService.mainApp` 实现登录自启注册、查询、取消与跳转系统设置，并提供可注入测试替身协议。
- [x] 改造 `LuckyClash/Services/NetworkStore.swift`，支持按 `owner` 引用计数申请/释放实时流量流，确保无消费者或 VPN 断开时零轮询。
- [x] 新增 `LuckyClashMac/MenuBarSpeedBadge.swift`，实现速率紧凑格式化与 `isTemplate = true` 双行等宽 `NSImage` 渲染。
- [x] 更新 `LuckyClashMac/LuckyClashMacApp.swift`，在 `MenuBarExtra` 标签接入实时网速显示开关与样式切换。
- [x] 更新 `LuckyClash/Pages/SettingsPage.swift`：
  - [x] 新增 macOS 专属「通用与桌面」分组（登录自启、菜单栏网速开关与样式）。
  - [x] 移除 `ProxyShareView`、`NetworkQualityView`、`DNSDiagnosticsView` 的 `#if !os(macOS)` 隐藏条件。
- [x] 增强 `LuckyClash/Widgets/Settings/ProxyShareView.swift`：
  - [x] 支持 macOS TUN 模式与本地系统代理模式双通道启停共享。
  - [x] 枚举并展示可用局域网 IPv4 地址列表。
  - [x] 新增「复制终端代理命令」按钮（自动处理可选鉴权 URL 编码）。
- [x] 适配 `LuckyClash/Widgets/Settings/NetworkQualityView.swift` 与 `DNSDiagnosticsView.swift` 在 macOS 下的排版与修饰符兼容性。
- [x] 核查 `Config/macOS/App.entitlements` 与 `Config/macOS/Tunnel.entitlements`，确认入站网络权限配置正确。
- [x] 新增 `LuckyClash/Services/DiagnosticReportBuilder.swift` 并在 `DiagnosticsView.swift` 增加「验收取证摘要」与「导出脱敏诊断包」功能。

## Phase 2：构建与自动化测试
- [x] 编写 `LuckyClashMacTests/MacDesktopEnhancementTests.swift`，覆盖登录自启状态映射、网速格式化、流量消费者引用计数、局域网命令转义、网卡过滤与诊断包脱敏。
- [ ] 执行 `sh ClashPrototype/build.sh` 重建并验证 `Clash.xcframework`（14 项共享测试通过）。
- [x] 运行 macOS Universal 构建与 `LuckyClashMacTests` 全量回归。
- [x] 运行 iOS 构建与 `LuckyClashTests` 全量回归。

## Phase 3：iOS 真机验收闭环
- [ ] 使用正式开发签名安装 LuckyClash 到 iOS 真机。
- [ ] 完成 `IOS-01` ~ `IOS-03`：局域网共享无鉴权/有鉴权、HTTP/SOCKS5、端口冲突与热重载真机测试。
- [ ] 完成 `IOS-04` ~ `IOS-06`：切网恢复、锁屏唤醒、按需连接（SSID 白名单）、大规则集内存与 OOM 取证测试。
- [ ] 修复真机发现的问题并补充回归测试，将结果归档到 `docs/LuckyClash-Proxy-Share-Validation.md` 并更新 `Todo.md`。

## Phase 4：macOS 实机验收闭环
- [ ] 将正式签名后的 `LuckyClashMac.app` 安装至 `/Applications`。
- [ ] 完成 `MAC-01` ~ `MAC-03`：System Extension 首装/拒绝/允许/升级、XPC 身份与多用户隔离、TUN 与系统代理双模式切换与复原。
- [ ] 完成 `MAC-04` ~ `MAC-07`：登录自启、菜单栏网速（含 CPU 占用检查）、macOS 局域网共享跨设备访问、DNS 排查与网络质量/STUN 实测。
- [ ] 修复实机发现的问题，归档完整证据至 `docs/LuckyClash-macOS-Validation.md`。
