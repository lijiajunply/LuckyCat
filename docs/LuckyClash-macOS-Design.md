# LuckyClash macOS 支持方案

日期：2026-12-01  
状态：P0 代码已接入，构建与单元测试通过；UI 自动化及真实安装/通道/网络验收待完成。实施与证据见 [macOS 验收记录](LuckyClash-macOS-Validation.md)。原始阶段出口条件仍保留；本轮经确认先完成代码与自动验证，再单独进行真实 VPN 验收。  
目标：在保留现有 iOS 能力的基础上，增加可独立安装、连接和日常使用的原生 macOS 客户端。

## 1. Spec

### 1.1 当前基础与差距

| 项目 | 仓库现状 | macOS 工作 |
| --- | --- | --- |
| 工程 | `LuckyClash.xcodeproj/project.xcproj` 中 App、隧道、Widget、测试均为 iOS 目标 | 增加独立 macOS 目标、Scheme、签名和打包配置；沿用现有工程格式 |
| 内核 | `ClashPrototype/build.sh` 已构建 `macos-arm64_x86_64`，并在当前 Mac 架构运行链接与启动探针 | 补齐两种架构构建检查及真实系统隧道验证；探针通过不代表整条 VPN 路径可用 |
| 框架准备 | `ClashPrototype/prepare-framework.sh` 已有 macOS slice 分支 | 改为明确识别支持的平台，校验架构和最低系统版本 |
| 业务 | 配置、订阅、覆写、备份、测速和诊断主要基于 Foundation 与 Clash SDK | 复用数据格式和逻辑，拆出平台策略与依赖 |
| 隧道 | `PacketTunnelProvider`、`ClashEngine`、`PacketFlowBridge` 已实现系统包桥与内核运行 | 复用 Provider 逻辑，增加 System Extension 启动与安装管理 |
| 控制通道 | `ClashLiveClient` 经 App Group 下的 `clash.sock` 访问内核，另有 Provider Message 协议 | 验证 System Extension 与用户进程的访问边界，不能假设目录相同 |
| 存储 | 多处硬编码 App Group；配置使用文件保护选项；旧配置凭据使用共享 Keychain | 配置化容器和凭据策略，验证用户态与系统态读写能力 |
| 界面 | `ContentView` 使用 TabView；扫码、主题、设置入口直接依赖 UIKit | 新增桌面导航、窗口、菜单栏，替换平台 API |
| 生命周期 | 刷新与订阅更新绑定 `ContentView.scenePhase`；内核有休眠/唤醒处理 | 将运行状态与可见窗口解耦，补齐关闭窗口、退出和多用户行为 |

现有 iOS 真机隧道与局域网共享仍有待验收项，见 [Todo.md](../Todo.md)。macOS 验收需单独记录，不继承 iOS 完成标记。

### 1.2 平台和分发决策

- 使用原生 SwiftUI macOS App，按需接入 AppKit；不以 Catalyst 或“iOS App 在 Mac 上运行”作为主线。
- 建议最低 macOS 15.0，与现有 Mac 探针编译目标一致；具体 API 可用性在首轮编译审计中确认。
- 目标产物为 Apple Silicon / Intel Universal；两种架构分别验收。若缺少 Intel 实机证据，应明确标为未验证。
- 默认采用 Developer ID 签名、Hardened Runtime、公证后的站外分发，安装到 `/Applications`。
- 该渠道使用 **Network Extension System Extension** 承载 Packet Tunnel。Mac App Store 渠道暂不建设，未来可单独增加 App Extension 包装。

Apple 的 [TN3134](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment) 规定：macOS Packet Tunnel 的 App Extension 包装限 App Store 分发，System Extension 支持 Developer ID 分发。此约束决定目标类型，不能只给当前 iOS Extension 增加 macOS 平台。

### 1.3 首发功能范围

| 优先级 | 能力 | 验收要求 |
| --- | --- | --- |
| P0 | TUN 连接、断开、状态恢复 | 首次授权可完成；App 重启后正确识别系统中的现有连接 |
| P0 | 配置导入 | 文件、粘贴文本、订阅 URL、`clash://` / `luckyclash://` 导入均保留预览确认 |
| P0 | 配置与订阅管理 | 导入、更新、编辑、删除、自定义聚合、活动配置热重载及失败回退 |
| P0 | 分流、节点与测速 | rule/global/direct、多策略组选择与持久化、自动组固定/解除固定 |
| P0 | 网络观测 | 流量、连接、请求历史、日志、内存、出口 IP；断开后停止实时轮询 |
| P0 | 覆写与资源 | DNS、附加规则、Providers、Geo 资源和最终配置预览沿用现有语义 |
| P0 | 数据流转 | 本地/WebDAV 加密备份与恢复；iOS 备份可导入，设备权限和路径重新生成 |
| P0 | 桌面操作 | 侧栏、菜单栏快速连接、打开主窗口、快捷键和完整错误提示 |
| P1 | 桌面增强 | 图片二维码识别、拖放导入、登录后启动、按需连接和局域网共享 |
| P1 | 高级诊断 | DNS/STUN/网络质量/服务可用性检测逐项验证后开放 |

首发不包含：修改 macOS 系统 HTTP/SOCKS 代理的独立模式、特权 helper、开机未登录 VPN、跨用户共享订阅、自动云同步、Mac Widget、iOS 控制中心移植、摄像头扫码和自动更新器。TUN 模式覆盖系统流量；全局/规则/直连是内核分流模式，不是另一套系统代理实现。

### 1.4 桌面交互规格

- 主窗口采用 `NavigationSplitView`，侧栏包含连接、配置、网络、设置；默认尺寸建议 1100 × 760，最小尺寸建议 900 × 640。
- 配置采用列表与详情布局；网络页针对大屏提供表格、搜索、排序、详情检查。复用卡片和业务组件，替换 iOS 专属布局与修饰器。
- 设置使用独立 `Settings` Scene；菜单提供导入、显示主窗口、连接/断开、设置和退出。建议 `⌘O` 导入、`⌘,` 设置，其他快捷键避免覆盖文本编辑行为。
- `MenuBarExtra` 展示连接状态、当前配置、当前节点、连接/断开和打开窗口；完整节点管理仍进入主窗口。
- 关闭最后一个窗口后 App 和菜单栏继续运行，VPN 保持连接；关闭窗口不释放全局连接服务。
- 正常退出默认先关闭按需重连，再断开 VPN，确认状态后退出；断开超时显示重试或明确退出选项。退出 App 不卸载系统扩展。
- App 意外崩溃后 VPN 可能继续运行；下次启动从系统状态恢复，不凭本地缓存显示“已断开”。锁屏维持连接，注销当前用户应结束其会话；快速用户切换不得向其他用户暴露配置或控制权。
- 授权引导区分“扩展待允许”“VPN 配置待允许”“需要重启”“配置无效”“内核启动失败”，允许取消和重试，禁止无限显示连接中。

### 1.5 架构与模块边界

```text
macOS Window / Settings / MenuBarExtra     iOS ContentView / AppIntents
                  \                       /
                   应用服务与配置模型
              配置、订阅、覆写、备份、诊断
                          |
                  TunnelController 接口
                 /                       \
       iOS NETunnelProviderManager   macOS 管理器 + 扩展激活服务
                 |                       |
            iOS .appex              macOS .systemextension
                 \                       /
              PacketTunnelProvider / ClashEngine
                   PacketFlowBridge → Clash SDK
```

1. `PrototypeVPN` 当前同时承担界面状态和大量业务，先引入窄接口 `TunnelController`，封装加载配置、连接/断开、状态观察和 Provider Message；保留现有公开业务方法逐步迁移，避免一次性重写。
2. `MacSystemExtensionService` 单独负责激活、替换、停用和错误映射；其状态与 VPN 连接状态分开建模。首次连接顺序为：检查安装位置 → 激活扩展 → 等待授权 → 保存/重载 VPN 配置 → 启动 → 等待内核就绪。
3. `PlatformEnvironment` 集中提供 Bundle ID、App Group/存储定位、Keychain 策略、网络能力和内存预算。iOS 原值保持兼容，macOS 标识符在开发者账户验证后确定。
4. `AppServices` 在 App 级持有唯一业务状态，供窗口、菜单栏和设置共享。实时订阅按消费者申请/释放；无窗口时仍保留必要状态观察，停止高频图表更新。
5. 共享代码先通过 target membership 复用；平台入口独立目录。确认编译边界后再考虑 Swift Package，不把包重构作为首发前置条件。

建议新增目录和目标（名称为拟定）：

```text
LuckyClashMac/                 # App 入口、桌面导航、菜单栏、系统集成
LuckyClashMacTunnel/           # System Extension 入口与平台包装
SharedPlatform/               # 平台配置、存储与隧道接口
Config/macOS/                 # App / Extension plist 与 entitlements
LuckyClashMacTests/            # macOS 服务与平台行为测试
LuckyClashMacUITests/          # 桌面关键流程
```

### 1.6 System Extension 与数据通道

- 增加 `LuckyClashMac` 和 `LuckyClashMacTunnel` 两个目标，扩展嵌入 App 的 `Contents/Library/SystemExtensions`，主 App 通过 `OSSystemExtensionRequest` 管理生命周期。
- 系统扩展提供独立可执行入口，尽早调用 `NEProvider.startSystemExtensionMode()`，并使用 `NetworkExtension/NEProviderClasses` 声明 Provider 映射；不能直接复用现有 `NSExtension` plist。
- 主 App 配置安装系统扩展所需 entitlement；App 和网络扩展在 Apple Development 开发签名时使用 `packet-tunnel-provider`，Developer ID 分发签名时使用 `packet-tunnel-provider-systemextension`，结合各自 provisioning profile 验证。开发签名和 Developer ID 导出分别检查。
- 签名、App Group 和 Keychain 标识符由统一配置注入，不能直接认定 iOS 的 `group.com.luckyfish.LuckyClash` 在系统进程中可用。
- **第一阶段必须验证**：App 与扩展各自 UID、容器位置、配置读写、Keychain 权限、Unix socket 长度与权限、Provider Message 大小和双向控制。System Extension 在全局上下文运行，当前用户目录和系统扩展目录不能视为同一目录。
- 数据通道优先验证现有 App Group + Unix socket 的最小改动路径。若不可行，增加经身份校验的 XPC 通道，由扩展持有自己的工作目录和 socket；配置通过受控接口传入，实时查询/事件经桥接返回。该分支需要单独实现和测试，不假定现有 Clash API 客户端可直接连接 XPC。
- 无论采用哪条路径，都需校验调用方签名与会话归属、限制数据大小、避免符号链接和宽松目录权限；禁止以全局可写目录或无鉴权 TCP 控制端口解决访问问题。
- 首发只支持一个活动用户会话。其他用户发起控制时返回明确冲突，注销后停止该会话并清理凭据和临时配置；不隐式接管另一用户的隧道。

安装位置、版本替换与授权回调依据 [Installing System Extensions and Drivers](https://developer.apple.com/documentation/systemextensions/installing-system-extensions-and-drivers)；独立入口依据 [startSystemExtensionMode](https://developer.apple.com/documentation/networkextension/neprovider/startsystemextensionmode())。

### 1.7 平台适配与数据兼容

- `QRCodeImportView` 的 UIKit 摄像头实现不加入 Mac target；P0 保留文本/文件导入，P1 用图片识别补齐二维码入口。
- `AppearanceSettingsView` 中 `UIColor` 和 `Color(uiColor:)` 使用平台颜色适配；`ConnectionPage` 的 `UIApplication.openSettingsURLString` 替换为 Mac 授权说明及可用系统入口，入口失效时仍显示手动路径。
- 审计 `keyboardType`、`textInputAutocapitalization`、`navigationBarTitleDisplayMode`、`topBarTrailing`、`navigationBarDrawer`、`fullScreenCover` 等 API，按平台提供等价实现。
- 将 `ClashTunnelStore`、`TunnelSnapshot`、`ClashLiveClient`、`VPNWidgetStatus` 中容器定位集中化；不让 Widget 依赖阻断 macOS Tunnel 编译。
- iOS 文件保护和 Keychain 可访问性选项按平台处理；Mac 存储要求私有目录、最小文件权限和原子写入。不得因文件保护 API 差异降级到公开目录。
- 文件导入使用 security-scoped URL；用户文件复制到受控目录后运行。备份恢复只迁移可移植数据，不迁移 VPN 授权、扩展状态、登录项、设备 Keychain 标识符或绝对路径。
- iOS 当前 48 MiB 内核预算保留；macOS 预算独立配置，通过小/大规则集测量后确定，不能直接删除内存压力处理。
- SSID 按需规则、`includeAllNetworks`、IPv6、私网绕过、DNS 和局域网共享逐项检查实际平台能力；不支持项隐藏或明确解释，不保存无效开关。

### 1.8 验收标准

1. 干净环境安装后，可完成系统扩展和 VPN 两类授权，导入配置并建立真实 TUN；取消、拒绝和重试都有可恢复状态。
2. 受控远端验证 IPv4/IPv6、TCP/UDP、DNS、规则/全局/直连模式；记录路由、解析与实际出口，排除出站回环，断开后恢复系统网络。
3. 活动配置热重载成功；失败保留旧运行态或明确回退重连，UI 展示实际状态，节点切换后出口查询不会显示旧结果。
4. 主窗口、菜单栏、系统 VPN 状态一致；关闭窗口、App 重启、崩溃恢复、睡眠唤醒、Wi-Fi/有线切换和无网络恢复均验证。
5. 注销和快速用户切换不泄露凭据、不出现跨用户控制；扩展升级/停用后无残留路由和不可用配置。
6. iOS 备份能导入 Mac，Mac 备份能恢复到支持相同 schema 的 iOS 版本；日志和导出诊断不含订阅令牌、密码和私钥。
7. Universal 构建及分发包签名/公证检查通过；至少在最低支持系统与当前系统验收，缺少硬件的项目明确记录。
8. iOS 现有构建、单元/UI 回归通过；原有待真机验证项保持独立记录。

## 2. Plan

### M0：打通可分发架构，先解决最大不确定性

建立最小 Mac App + System Extension，在正常安全设置下安装、激活、建立测试 VPN。核实签名能力、容器/Keychain/控制通道和双架构 SDK。默认先验证共享目录方案，失败再实现 XPC 桥接。

**出口条件**：形成可重复操作记录，真实包流、配置交付、状态消息和实时控制均有证据。若跨进程共享失败，完成替代通道验证后才能进入业务迁移。证书/权限缺失应记录为外部依赖，UI 模拟不能替代此里程碑。

### M1：建立共享业务与平台边界

从 `PrototypeVPN` 提取隧道控制接口，引入平台配置和存储策略；拆开 Widget 写入与核心隧道职责；建立 macOS 独立 Scheme 和测试目标。优先保持 iOS 行为和数据 schema。

**出口条件**：两端都可构建，共享模型/导入/覆写/备份测试通过，Mac 可加载配置并连接；未修改的第三方 Adapter 保持原样。

### M2：完成桌面主流程

建立侧栏、配置详情、网络表格、独立设置和菜单栏；完成导入、订阅、测速、策略切换、覆写、备份和日志的共享逻辑接入。统一窗口外生命周期与用户退出策略。

**出口条件**：从首次启动到导入、连接、选节点、热重载、诊断、断开的完整流程可操作；授权失败和无配置状态有清晰引导。

### M3：网络稳定性与平台差异

完成睡眠/唤醒、切网、DNS/IPv6、App 崩溃、用户切换、扩展异常退出及升级测试；校准资源预算。P1 能力逐项验证后开启，未验证的能力保持隐藏或禁用并说明。

**出口条件**：验收矩阵有日志和抓包等证据；正常停止和异常停止的网络恢复行为明确；iOS 回归无新增失败。

### M4：形成发布候选

生成 Universal 归档和安装包，完成 Developer ID 签名、公证、staple、Gatekeeper 与干净机器安装验证；整理卸载/修复操作。沿用现有原型文档中的私有符号和第三方许可发布前置项，核查实际产物及对应源码材料。

**出口条件**：可交付安装包、构建复现说明、已知限制和验收记录。本文只规划，不执行签名发布或修改用户 VPN。

关键路径：`M0 → M1 → M2 → M3 → M4`。工期在 M0 明确 IPC 和签名路径后估算；不以已有 macOS slice 作为低成本移植的承诺。

## 3. Task

下表按原方案的完整完成标准追踪；代码接入不等于真实验收通过。未具备安装、签名或真实包流证据的任务继续保持未完成，具体实现与自动测试进展见验收记录。

| ID | 状态 | 任务与涉及位置 | 依赖 | 完成标准 |
| --- | --- | --- | --- | --- |
| T01 | [x] | 审计 `project.xcproj`、平台 API、SDK 符号和最低版本 | 无 | 平台阻塞清单、target membership 和构建方案明确 |
| T02 | [ ] | 增加 Mac App/System Extension 目标、plist、entitlements、Scheme | T01 | 正确嵌入 `.systemextension`，开发签名产物可校验 |
| T03 | [ ] | 实现最小扩展入口、激活服务及安装位置检查 | T02 | 正常安全设置下完成允许、拒绝、重试、升级和需重启状态验证 |
| T04 | [ ] | 验证容器、Keychain、Unix socket、Provider Message 和用户边界 | T03 | 记录双方 UID/路径/权限及配置读取、控制读写结果 |
| T05 | [ ] | 决定并验证配置/控制传输；必要时实现 XPC 桥 | T04 | 真实扩展可读配置、接收命令并回传实时事件；身份校验通过 |
| T06 | [ ] | 校验两种 Mac 架构内核；收紧 `prepare-framework.sh` 平台选择 | T01 | arm64/x86_64 编译链接成功，宿主运行探针；现有 iOS slice 不受影响 |
| T07 | [ ] | 复用包桥和 `ClashEngine`，运行最小真实 VPN | T05、T06 | TCP/UDP/DNS/双栈与停止后的路由恢复有证据；完成 M0 |
| T08 | [ ] | 提取 `TunnelController`、`PlatformEnvironment`、能力与预算策略 | T07 | iOS 与 Mac 均通过同一业务入口控制各自隧道 |
| T09 | [ ] | 集中存储定位、文件权限、Keychain 与备份迁移策略 | T05、T08 | Mac 两进程读写正常，iOS 旧数据可加载，两端备份互通 |
| T10 | [ ] | 解耦 Widget 状态发布并建立 Mac 单元测试目标 | T08 | Mac 隧道无 iOS Widget 依赖；两端基础回归通过 |
| T11 | [ ] | 新建 Mac AppServices、侧栏、窗口与 Settings Scene | T08 | 所有窗口与设置共享单一状态，桌面尺寸和键盘操作可用 |
| T12 | [ ] | 改造导入入口、文件访问、主题颜色和 iOS 专属修饰器 | T09、T11 | 文件/文本/URL/深链导入预览可用，无 UIKit 编译依赖 |
| T13 | [ ] | 接入配置、订阅、聚合、测速、节点与覆写管理 | T12 | 活动配置热重载及失败回退、选择持久化通过验收 |
| T14 | [ ] | 接入网络表格、请求历史、日志、流量和出口状态 | T05、T11 | 刷新、暂停、导出和状态失效处理正确，无重复订阅 |
| T15 | [ ] | 实现 MenuBarExtra、菜单命令、退出与窗口关闭行为 | T11、T13 | 菜单栏可独立连接，关闭窗口保持连接，退出先停用按需并断开 |
| T16 | [ ] | 完成断网/切网/睡眠/崩溃/多用户/升级恢复矩阵 | T13–T15 | 每个场景有预期、结果和证据，残留路由/凭据问题已解决 |
| T17 | [ ] | 按平台验证按需、LAN、图片二维码、登录项和高级诊断 | T16 | 逐项记录支持状态，未验证项不作为首发承诺 |
| T18 | [ ] | 完成最低/当前系统、双架构与 iOS 回归 | T16 | 自动测试与人工网络验收分别记录，硬件缺口明确 |
| T19 | [ ] | 核查发布产物私有符号、许可通知与对应源码 | T06 | 现有发布前置问题有处置记录，材料覆盖实际二进制与数据资源 |
| T20 | [ ] | 归档、Developer ID 签名、公证和干净环境安装/升级/卸载验证 | T18、T19、签名资源可用 | 发布候选安装包与可复现说明完整，默认 Gatekeeper 设置下可用 |

T17 为增强项，可按首发进度后置；不阻塞 T18–T20 的 P0 发布验证。实施时为每个完成项补充提交、测试命令和证据位置，不以编译通过代替真实 VPN 验收。
