# 局域网共享验收

## 内核重建与自动回归

将 Go 1.26.11 的 `bin` 放到 PATH 首位，在项目根目录执行：

```sh
sh ClashPrototype/build.sh
```

脚本从锁定的上游版本重建框架，应用仓库中的 `optional_proxy_auth.patch`，运行共享相关测试后安装框架。补丁仅在用户名和密码同时为空时关闭鉴权；只提供一项凭据仍会报错，原有局域网来源过滤保持生效。

自动回归覆盖 HTTP 无鉴权访问、SOCKS5 无鉴权协商、控制 API、开启/关闭/再次开启鉴权，以及热重载后 HTTP 缺少凭据返回 407、错误密码返回 403、正确密码通过和 SOCKS5 协商方法切换。另运行上游生命周期、端口冲突、凭据校验及来源过滤测试。

## 真机与另一台局域网客户端

### 导入端口冲突回归

导入包含 `mixed-port: 7890` 的配置（另覆盖 `port`、`socks-port`、`listeners` 和 `tunnels`），连接 VPN 后在 7890 启动共享，应可成功。iOS 隧道启动和热重载会从运行副本中移除独立代理监听配置，并设置 `allow-lan: false`；原始配置保留，共享监听由共享 API 创建。

共享开启时切换到同样声明 7890 的配置，确认热重载成功且共享端口、鉴权状态不变。停止共享后，7890 不应留下导入配置的代理监听。若端口被其他进程占用，应显示中文提示并允许改用其他端口。

本地使用仓库内的 Clash 框架及 iOS 运行模式复现了导入 `mixed-port` 后同端口共享失败；应用运行配置策略后，启动共享、热重载保留共享和重新开启鉴权均通过。此项验证使用 macOS 上的 packet-flow 桥接探针，不能替代 iOS 真机局域网访问验收。

### 客户端访问

手机和客户端连接同一 Wi-Fi，确认路由器未开启客户端隔离。在手机连接 LuckyClash VPN 后进入「设置 → 局域网共享」，记录显示的地址和端口。客户端设置以下变量（替换示例地址）：

```sh
share_host=192.168.1.100
share_port=7890
```

关闭「需要用户名和密码」并启动共享后，在另一台客户端执行：

```sh
curl --noproxy '' --max-time 15 --proxy "http://$share_host:$share_port" https://example.com/
curl --noproxy '' --max-time 15 --proxy "socks5h://$share_host:$share_port" https://example.com/
```

两者均应返回页面。停止共享后，两个命令均应无法连接代理。

重新开启鉴权，设置临时测试账号并启动共享。以下命令会提示输入密码：

```sh
curl --noproxy '' --max-time 15 --proxy "http://$share_host:$share_port" --proxy-user user https://example.com/
curl --noproxy '' --max-time 15 --proxy "socks5h://$share_host:$share_port" --proxy-user user https://example.com/
```

正确密码应通过；错误密码和不提供凭据应失败。随后验证：

- 更新或切换活动配置，确认热重载后共享端口及鉴权状态保留，重复两种协议请求。
- 锁屏再唤醒、应用切到后台后重复请求，记录是否持续可用。
- Wi-Fi 切换或断开后，确认旧地址不可达；回到 Wi-Fi 时重新查看地址并验证。
- 停止 VPN，确认共享端口关闭；再次启动 VPN 后检查共享实际状态，避免假定共享会自动恢复。
- 重复开启鉴权 → 关闭鉴权 → 开启鉴权，每一步均验证无密码、错误密码、正确密码的结果。

验收记录应包含设备/iOS 版本、客户端系统、网络环境、每步实际结果及诊断日志。目前仓库内自动测试不能替代上述真机结果；完成前保留 Todo 中的待验证标记。
