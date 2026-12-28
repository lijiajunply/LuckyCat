# LuckyClash 增强方案总览（`changes/`）

日期：2026-12-28  
目标：缩小 LuckyClash 与 Surge / Shadowrocket 的核心差距，围绕**真机稳定性与 macOS 桌面完整度**、**iCloud 自动同步**、**MitM + Rewrite + Script（含 Apple Intelligence 地区/服务接入能力）**三大方向制定可落地的工程方案。

## 方案目录与推荐推进顺序

| 序号 | 目录 | 主题 | 复杂度 | 推荐顺序 |
| --- | --- | --- | --- | --- |
| 01 | [01-device-validation-and-macos-enhancements](./01-device-validation-and-macos-enhancements/) | iOS/macOS 真机验收闭环 + macOS 诊断与桌面增强（登录自启、菜单栏实时网速、局域网共享、开放 DNS/网络质量诊断） | 中 | **第一阶段**（先稳底座与双端体验） |
| 02 | [02-icloud-auto-sync](./02-icloud-auto-sync/) | iCloud 自动同步（CloudKit 私有库 + 增量同步 + 冲突解决 + 端到端加密选项） | 中高 | **第二阶段**（打通双端无缝漫游） |
| 03 | [03-mitm-rewrite-script](./03-mitm-rewrite-script/) | MitM（HTTPS 解密）+ Rewrite + JS Script / Module 体系（面向 Apple Intelligence / ChatGPT 流量改写与通用脚本生态） | 高 | **第三阶段**（重型网络与脚本引擎） |

## 每份方案的标准文档结构

每个方案目录下均包含以下 5 类文档：

1. `design.md`：总体架构、Mermaid 流程图/时序图、UI 线框图与交互设计、安全与资源边界。
2. `spec.md`：功能需求规格、数据模型与接口定义、边界条件与非目标。
3. `test.md`：单元/集成/UI 测试矩阵、真机与跨设备验收清单、性能/内存基准。
4. `plan.md`：分阶段里程碑、文件改动清单、依赖关系与风险回滚预案。
5. `task.md`：原子级可执行任务拆解清单（checkbox 跟踪）。

## 跨方案依赖关系

```mermaid
flowchart LR
    S01["01 真机验收与 macOS 增强<br/>(稳固 iOS/macOS 隧道、XPC、局域网共享)"]
    S02["02 iCloud 自动同步<br/>(统一双端 Profile/Overrides/偏好同步)"]
    S03["03 MitM + Rewrite + Script<br/>(CA 证书、解密代理、改写与脚本引擎)"]

    S01 -->|"双端基础链路验证通过"| S02
    S01 -->|"iOS 50MB 内存与 macOS 通道稳固"| S03
    S02 -.->|"可选：同步 Rewrite/Module 配置<br/>(不含 CA 私钥)"| S03
```
