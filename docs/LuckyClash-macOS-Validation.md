# macOS 实施与验收记录

日期：2026-12-01。范围：原生 macOS P0 代码、构建与自动测试。真实扩展安装、授权和 VPN 网络验收按本轮约定单独进行。

## 已接入的代码

- 新增 `LuckyClashMac`、`LuckyClashMacTunnel`、Mac 单元/UI 测试目标及 `LuckyClashMac`、`LuckyClashMacUI` Scheme，保留现有工程格式和 iOS 目标。
- 最低 macOS 15.0；SDK 与 App/System Extension 均构建 arm64、x86_64。系统扩展嵌入 `Contents/Library/SystemExtensions`，使用 Bundle ID 命名。
- `TunnelController` 封装系统管理器加载、保存、启动、停止及 Provider Message；`PrototypeVPN` 保留导入、订阅、选择、测速、覆写、热重载、备份等业务入口。
- `PlatformEnvironment` 集中容器、平台标识、Keychain、权限和内存预算。iOS 保留原目录和文件保护。Mac 配置使用私有目录、0600 文件、原子替换、有界读取并拒绝文件符号链接。
- Mac 采用 AppServices 单一状态、侧栏、配置列表/详情、连接/请求/日志表格、独立设置、菜单栏及导入快捷键。关闭窗口保持进程与 VPN，释放高频网络显示订阅；退出先停用按需规则并等待断开，失败提供重试、取消退出或明确退出。
- 文本、文件、HTTPS 与深链导入保留预览；文件采用 security-scoped 访问。配置、订阅、聚合、策略、资源、备份、WebDAV 等复用现有实现。
- 系统扩展激活/替换/停用服务具备独立状态、安装位置检查、等待超时和取消等待；正常退出不卸载扩展。

## 控制通道和运行目录

选择 **XPC 控制桥接**，不依赖系统扩展默认容器与登录用户容器恰好相同。

1. App 在系统 VPN 配置中携带当前 UID 与受控 App Group 容器位置。扩展按当前控制台用户、用户主目录、容器所有者、目录权限和符号链接检查接收这些值；不接受任意目录。
2. 扩展只在该会话活动期间接受控制。登录用户变化时终止隧道；App 也监听会话变化。其他用户的系统管理器不能被当前 App 接管。
3. 内核使用 root 私有的 `/Library/Application Support/com.luckyfish.LuckyClashMac/<uid>` 工作目录和 socket。配置移除独立监听入口，将 Provider 缓存路径改写到私有目录；本地 Provider 只能从用户受控资源目录复制。Geo 资源通过有界、拒绝文件链接的读取复制到运行目录。正常停止/启动失败后清理运行目录。
4. XPC listener 和 client 均配置代码签名要求：Apple 签发的同 Team 签名与明确的 App/扩展 Bundle ID。服务端继续检查 UID 与当前会话，每连接独立流，限制连接数与消息块大小。
5. App 为未修改的 SDK 提供私有 Unix socket 中继。该中继只接受当前 App 进程的内核报告 PID，避免同用户其他程序借用 App 身份；数据经 XPC 转发到扩展私有 socket。
6. 实际签名、Mach service 注册、流传输、容器访问和断连行为仍必须安装后实测。单元测试和编译结果不构成该通道已经实际贯通的证据。

签名参数位于工程与 `Config/macOS`。默认沿用 Team `8G4H6J3XHN`，App ID 为 `com.luckyfish.LuckyClashMac`，扩展为 `.Tunnel`；更换 Team 时同步注册能力、容器和 Keychain 组。无签名/临时签名产物仅供构建与 UI/单元测试，不可用于验证真实 XPC 身份或系统扩展安装。

开发构建使用 Apple Development 签名，App 与 Tunnel 的 Network Extension entitlement 均为 `packet-tunnel-provider`，与 Mac Team Provisioning Profile 一致。`.systemextension` 包装本身不要求开发签名使用 `-systemextension` 后缀。通过 Developer ID 对外分发时，两者才改用 `packet-tunnel-provider-systemextension`，并使用对应的 Developer ID 描述文件；不能将该分发权限直接用于当前开发描述文件。参见 [Apple Network Extensions entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension)。

## 可复现命令

在项目根目录执行。日志和产物写入 `/tmp`，不会安装扩展或修改 VPN。

```sh
# Universal 编译；仍需真实签名才能安装扩展
xcodebuild -project LuckyClash.xcodeproj -scheme LuckyClashMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath /tmp/LuckyClashMac-release CODE_SIGNING_ALLOWED=NO build

# Mac 单元测试：临时测试签名，移除生产权限，测试进程使用隔离目录及替身控制器
xcodebuild -project LuckyClash.xcodeproj -scheme LuckyClashMac \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/LuckyClashMac-unit \
  CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM= \
  -only-testing:LuckyClashMacTests test

# 需要系统允许 Xcode 的 UI 自动化
xcodebuild -project LuckyClash.xcodeproj -scheme LuckyClashMacUI \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/LuckyClashMac-ui \
  CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM= \
  -only-testing:LuckyClashMacUITests -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 test

# iOS 单元与关键 UI 回归；替换为本机可用的模拟器
xcodebuild -project LuckyClash.xcodeproj -scheme LuckyClash \
  -configuration Debug -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath /tmp/LuckyClashIOS-build CODE_SIGNING_ALLOWED=NO \
  -only-testing:LuckyClashTests \
  -only-testing:LuckyClashUITests/LuckyClashUITests/testPastePreviewSaveAndDeleteProfile \
  -only-testing:LuckyClashUITests/LuckyClashUITests/testURLImportSheet \
  -only-testing:LuckyClashUITests/LuckyClashUITests/testNetworkPageShowsIdleState test
```

## 自动验证结果

以下为本轮结果。临时日志、构建产物和覆盖率文件不纳入版本控制；真实验收仍未开始。

| 检查 | 结果 | 证据 |
| --- | --- | --- |
| Mac Debug Universal 构建 | 通过，App 与扩展均含 arm64/x86_64 | `/tmp/luckyclash-mac-universal.log` |
| Mac Release Universal 构建 | 通过；已检查实际架构、系统扩展目录、Mach service 与 Provider 映射 | `/tmp/luckyclash-mac-release.log` |
| Mac 单元测试 | 最终 Bundle 直接运行：130 项、26 个 suite 全部通过；含存储/链接/大小限制、会话隔离、二进制传输、备份迁移、运行配置约束和共享业务测试 | `/tmp/luckyclash-mac-direct-test.log`；构建日志 `/tmp/luckyclash-mac-test-build.log` |
| Mac UI 测试 | 未执行成功：运行器初始化失败，`Timed out while enabling automation mode`；不能记为用例通过 | `/tmp/luckyclash-mac-ui-test.log` |
| iOS 模拟器 App/隧道/Widget 构建 | 已通过 | `/tmp/luckyclash-ios-build.log` |
| iOS 单元测试 | 前一轮 121 项、25 个 suite 通过；后续最终共享代码编译回归通过 | `/tmp/luckyclash-ios-test.log` |
| iOS 关键 UI 回归 | 未完成：后续自动化会话启动等待，已停止，未记录为通过 | `/tmp/luckyclash-ios-final-test.log` |

普通 Xcode 测试会话在 UI 自动化尝试后出现启动等待；因此用 `build-for-testing` 构建最终 Mac 单元测试 Bundle，再直接运行 XCTest/Swift Testing，结果为 130 项通过。可复现的无 UI 替代命令如下：

```sh
xcodebuild -project LuckyClash.xcodeproj -scheme LuckyClashMac \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/LuckyClashMac-unit CODE_SIGNING_ALLOWED=NO build-for-testing
LUCKYCLASH_TESTING=1 \
LLVM_PROFILE_FILE=/tmp/luckyclash-mac-unit-%p.profraw \
DYLD_LIBRARY_PATH=/tmp/LuckyClashMac-unit/Build/Products/Debug/LuckyClashMac.app/Contents/MacOS \
/Applications/Xcode.app/Contents/Developer/usr/bin/xctest \
  /tmp/LuckyClashMac-unit/Build/Products/Debug/LuckyClashMac.app/Contents/PlugIns/LuckyClashMacTests.xctest
```

框架准备脚本还通过未知平台和 SDK 最低版本高于目标系统的拒绝测试。Mac Release 的包结构检查已确认实际产物为两种架构，扩展位于预期的 `SystemExtensions` 目录，声明与编译的 Provider 模块一致。

## 真实验收门槛

下面全部未验证。M0 的真实安装/通道/包流出口条件以及整体 P0 验收不能因此标记完成。

| 场景 | 必须记录的证据 |
| --- | --- |
| 正式开发签名与 Developer ID 能力 | App/扩展签名、provisioning 与实际 entitlement；Group/Keychain/Mach service 标识一致 |
| 首装、拒绝、允许、取消等待、重试、升级需重启、停用 | 默认安全设置下的操作结果；安装至 `/Applications`，不禁用 SIP 或 Gatekeeper |
| 用户目录、Keychain、XPC | 双方身份、容器、权限；未授权签名/其他用户连接被拒绝；真实配置与事件传递 |
| IPv4/IPv6、TCP/UDP、DNS、分流和路由 | 受控远端出口、解析、路由与断开后的恢复；排除出站回环 |
| 热重载与节点切换 | 运行配置及出口变化；失败时旧连接保留或明确回退 |
| 生命周期 | 主窗口/菜单栏/系统 VPN 一致；关窗、退出、崩溃恢复、睡眠、切网、断网恢复 |
| 多用户和清理 | 快速用户切换、注销、异常停止和升级后的控制权、凭据、私有目录及路由状态 |
| 跨端备份 | 同 schema 的真实 iOS → Mac 与 Mac → iOS；不迁移授权、绝对路径或按需授权状态 |
| 资源与兼容 | 小/大规则集内存、CPU 与稳定性；最低系统与当前系统；Intel 实机运行 |

macOS 初始内核预算为 128 MiB，保留压力处理，尚未校准。iOS 48 MiB 不变。macOS 按需、LAN 共享、摄像头/图片二维码、登录启动、网络质量/DNS 高级诊断等 P1 入口暂不开放。M4 的公证、安装包、干净环境升级/卸载与第三方许可发布审计未执行。
