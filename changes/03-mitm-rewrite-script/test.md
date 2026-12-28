# Test Plan：MitM + Rewrite + Script 体系

## 1. 单元测试与内核测试

### 1.1 Swift 侧单元测试（`LuckyClashTests` & `LuckyClashMacTests`）

| 测试套件 | 测试用例 | 验证目标 |
| --- | --- | --- |
| `MitMCertificateTests` | Root CA 生成、ECDSA P-256 签名验证、叶证书 SAN 匹配、Keychain `ThisDeviceOnly` 属性校验 | 验证证书符合 Apple 825 天规范且私钥不可同步/不可导出 |
| `ModuleParserTests` | 解析完整 `.sgmodule`（`[Rule]`、`[URL Rewrite]`、`[Header Rewrite]`、`[Map Local]`、`[Script]`、`[MITM]` `%APPEND%`、排除项 `-host`、`{{{arg}}}` 替换） | 验证语法解析准确，非法通配符 `*` 被拒绝 |
| `RewriteEngineTests` | 302/307 重定向、reject/reject-200/reject-dict、正则捕获组替换、Header 增删改、Map Local | 验证所有原生改写动作与优先级顺序 |
| `JSScriptRuntimeTests` | `$request`/`$response` 修改、短路响应、`$persistentStore` 隔离、3 秒死循环超时强制中断、异常 Fail-Open | 验证 `JavaScriptCore` 沙箱安全性与稳定性 |
| `PinningGuardTests` | 连续收到 `bad_certificate` / `unknown_ca` 后自动加入熔断排除表 | 验证证书固定保护机制可防止系统服务瘫痪 |

### 1.2 Go 内核侧测试（`ClashPrototype`）
- 白名单精准匹配（通配符 `*.example.com` 命中、排除 `-sub.example.com` 绕过、非白名单走原生透传零额外分配）。
- 本地 HTTPS 测试服务：验证 HTTP/1.1 与 HTTP/2 MitM 握手、叶证书 LRU 缓存淘汰（>64 域名不泄漏内存）。
- SSE（`text/event-stream`）流式响应测试：验证首字节延迟 `< 20ms`，不会等待流结束才转发。
- Body 超限测试（>2 MB）：验证自动跳过缓存直接流式透传，不触发 OOM。

---

## 2. 集成测试与场景验收矩阵

### 2.1 iOS & macOS 真机验收表

| 编号 | 场景 | 操作步骤 | 预期结果 |
| --- | --- | --- | --- |
| MITM-01 | CA 生成与系统信任（iOS） | 生成 CA → 点击安装 `.mobileconfig` → 完成描述文件安装与证书信任设置 → 返回 App | 信任状态自动变为绿色「已受信任」；私钥不存在于导出备份或 iCloud |
| MITM-02 | CA 生成与系统信任（macOS） | 生成 CA → 钥匙串设为始终信任 → 返回 App | 信任检测通过；Safari/curl 信任本地签发叶证书 |
| MITM-03 | URL / Header Rewrite & Map Local | 导入测试模块，对自建 HTTPS 端点执行 Header 改写、302 跳转与 Map Local JSON 替换 | 客户端收到改写后的 Header 与 Mock JSON，抓包详情页完整展示 |
| MITM-04 | JS Script 改写响应体 | 启用 `http-response` JS 脚本修改 JSON 字段（模拟地区/配置改写） | 返回 JSON 被准确改写；脚本 `console.log` 可在日志页查看 |
| MITM-05 | 证书固定（Pinning）自动熔断 | 故意将一个启用强 Pinning 的域名加入 MitM 白名单并访问 | 握手失败触发 Pinning 告警并自动熔断绕过，二次访问恢复正常 |
| MITM-06 | SSE 流式输出（ChatGPT 场景） | 在启用 MitM 引擎与 AI 路由模块下，访问 ChatGPT / OpenAI 流式对话接口 | 打字机流式输出顺畅无卡顿，不因 Body 缓冲阻塞 |
| MITM-07 | Apple Intelligence 综合网络验证 | 在具备系统资格的设备上启用 AI 固定节点 + 防泄漏 + 自定义地区/接口模块，触发 Siri / ChatGPT 扩展请求 | 强 Pinning Apple 域名正常透传不报错，目标改写接口生效，ChatGPT 扩展正常返回 |
| MITM-08 | iOS 50 MB 内存压力测试 | 开启 MitM + 10 个脚本规则 + 连续发起 200 次解密请求与 20 次大文件下载 | PacketTunnel 峰值内存 `< 45 MB`，无 Jetsam 崩溃；空闲 60 秒后内存回落 |

---

## 3. 安全回归必检项

- 尝试在 UI 或 `.sgmodule` 中写入 `hostname = *` → 必须被拦截并提示安全原因。
- 尝试通过 `ProfileBackup` / `DiagnosticReportBuilder` / MCP 导出数据时 → 确认不包含 Root CA 私钥与未脱敏的 `Authorization` / `Cookie` 头。
- 关闭 MitM 总开关后 → 确认全部流量立即恢复原生零开销透传，叶证书缓存清空。
