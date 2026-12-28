# Plan：iOS/macOS 真机验收闭环与 macOS 桌面增强

## 1. 分阶段实施路线

### Milestone 1：macOS 桌面增强代码落地（预计 2–3 天）
- 实现 `MacLoginItemService`（`SMAppService.mainApp` 包装 + 协议抽象）。
- 扩展 `NetworkStore` 流量消费者引用计数，实现菜单栏实时网速视图与双行模板图渲染。
- 解除 `SettingsPage` 中 `ProxyShareView`、`NetworkQualityView`、`DNSDiagnosticsView` 的 `#if !os(macOS)` 限制，并补齐 macOS 局域网共享在本地代理模式与 TUN 模式下的统一桥接与「复制终端命令」功能。
- 新增 `DiagnosticReportBuilder` 与本地诊断页导出入口。

### Milestone 2：自动化测试与 Universal 构建回归（预计 1 天）
- 补齐上述模块的单元测试与 macOS UI 测试。
- 运行 `ClashPrototype/build.sh` 重建并验证 `Clash.xcframework`。
- 完成 iOS + macOS Debug/Release Universal 构建与全量单测回归。

### Milestone 3：iOS & macOS 真机验收与缺陷修复（预计 2–3 天）
- 依次执行 `test.md` 中 `IOS-01..06` 与 `MAC-01..07` 全部真机用例。
- 针对真机暴露的签名、防火墙、切网恢复、内存峰值或 XPC 边界问题进行定点修复并补加回归测试。
- 归档真机验收证据，更新 `Todo.md`、`docs/LuckyClash-Proxy-Share-Validation.md` 与 `docs/LuckyClash-macOS-Validation.md`。

---

## 2. 涉及文件变更清单

### 新增文件
- `LuckyClashMac/MacLoginItemService.swift` — 登录自启服务与测试协议
- `LuckyClashMac/MenuBarSpeedBadge.swift` — 菜单栏紧凑网速格式化与双行 `NSImage` 渲染
- `LuckyClash/Services/DiagnosticReportBuilder.swift` — 脱敏真机验收诊断包构建器
- `LuckyClashMacTests/MacDesktopEnhancementTests.swift` — 登录自启、菜单栏格式化、局域网命令与网卡枚举单测

### 修改文件
- `LuckyClash/Services/NetworkStore.swift` — 消费者引用计数化的流量订阅管理
- `LuckyClashMac/LuckyClashMacApp.swift` — 接入菜单栏实时网速显示与样式切换
- `LuckyClash/Pages/SettingsPage.swift` — 开放 macOS 局域网共享、DNS 排查、网络质量/STUN，新增「通用与桌面」设置段
- `LuckyClash/Widgets/Settings/ProxyShareView.swift` — 适配 macOS 双模式提示、多网卡 IP 展示与「复制终端命令」
- `LuckyClash/Widgets/Settings/NetworkQualityView.swift` & `DNSDiagnosticsView.swift` — 清除 UIKit 专属修饰符以完美适配 macOS
- `LuckyClash/Widgets/Settings/DiagnosticsView.swift` — 增加验收取证摘要与导出按钮
- `Config/macOS/App.entitlements` & `Config/macOS/Tunnel.entitlements` — 核对并补齐 `network.server` 权限
- `Todo.md`、`docs/LuckyClash-Proxy-Share-Validation.md`、`docs/LuckyClash-macOS-Validation.md` — 验收完成后更新实测记录

---

## 3. 风险与回滚策略

| 风险 | 影响 | 缓解与回滚 |
| --- | --- | --- |
| macOS `MenuBarExtra` 频繁重绘导致 CPU 偏高或菜单闪烁 | 影响常驻体验 | 采用 1Hz 节流 + 字符串未变化跳过绘制；提供开关默认关闭，可随时一键关闭回退为纯图标 |
| macOS System Extension 监听局域网端口被系统防火墙静默拦截 | 局域网设备连不上 | UI 明确提示防火墙配置步骤；实机验收阶段单独覆盖防火墙开启/关闭两种状态 |
| 真机验收发现 iOS 切网或大规则集 OOM | 阻塞发版 | 利用 `DiagnosticReportBuilder` 捕获 `ClashConsumeOOMEvidence` 与启动解释，优先调优 `memoryLimit` 与切网清理时机 |
| Developer ID 与 Apple Development 签名 entitlement 差异 | 扩展无法加载 | 严格遵循 `LuckyClash-macOS-Validation.md` 区分开发/分发配置，验收脚本先校验 `codesign -d --entitlements` |
