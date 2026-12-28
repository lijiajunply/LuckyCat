import Foundation

nonisolated enum AIControlTools {
    static let catalog: [AIToolDescriptor] = [
        // MARK: - L0 Read-Only Tools
        AIToolDescriptor(
            name: "get_vpn_status",
            description: "获取当前 VPN 连接状态、分流模式、活动配置、实时速率、累计流量与内核内存占用。",
            riskLevel: .readOnly,
            inputSchema: schema(properties: [:], required: [])
        ),
        AIToolDescriptor(
            name: "list_profiles",
            description: "列出所有已导入的配置（自动脱敏订阅 URL 中的密钥与参数）。",
            riskLevel: .readOnly,
            inputSchema: schema(properties: [:], required: [])
        ),
        AIToolDescriptor(
            name: "list_strategy_groups",
            description: "列出配置中的策略组、当前选中节点、自动组实际落点以及最近测速延迟。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "可选，目标配置 UUID；省略时使用当前活动配置。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "get_active_connections",
            description: "查询当前活跃网络连接，可按目标域名关键字过滤。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "hostFilter": prop("string", "可选，按目标主机名/IP 子串过滤（不区分大小写）。"),
                    "limit": prop("integer", "可选，返回条数上限，默认 50，最大 200。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "get_closed_requests",
            description: "查询近期已关闭的请求历史，用于排查域名分流与耗时。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "hostFilter": prop("string", "可选，按目标主机名子串过滤。"),
                    "limit": prop("integer", "可选，返回条数上限，默认 50，最大 200。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "get_recent_logs",
            description: "查询近期内核日志（自动脱敏敏感凭据），可按日志级别和关键词过滤。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "level": prop("string", "可选，日志级别：debug / info / warning / error。"),
                    "keyword": prop("string", "可选，按日志内容子串过滤。"),
                    "limit": prop("integer", "可选，返回条数上限，默认 80，最大 300。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "query_rules",
            description: "分页查询运行中内核的分流规则列表或命中统计。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "hitsOnly": prop("boolean", "可选，true 时按命中次数返回已命中规则；默认 false。"),
                    "offset": prop("integer", "可选，分页偏移，默认 0。"),
                    "limit": prop("integer", "可选，分页条数，默认 50，最大 200。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "diagnose_dns",
            description: "通过运行中的 Clash 内核查询指定域名的 DNS 解析结果。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "domain": prop("string", "要查询的域名，例如 github.com。"),
                    "recordType": prop("string", "可选，记录类型：A 或 AAAA，默认 A。")
                ],
                required: ["domain"]
            )
        ),
        AIToolDescriptor(
            name: "check_outbound_ip",
            description: "检测当前网络出口 IP、地区、ASN、机构与风险类型。",
            riskLevel: .readOnly,
            inputSchema: schema(properties: [:], required: [])
        ),
        AIToolDescriptor(
            name: "check_service_availability",
            description: "检测主流服务（Claude、ChatGPT、Gemini、Cursor、Google、YouTube、Netflix 等）的可达性与地区限制。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "targets": arrayProp("string", "可选，目标名称列表（如 Claude、ChatGPT、Google）；省略时检测全部 AI 与常用目标。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "test_node_latency",
            description: "对指定策略组或节点列表发起延迟测速并返回最快可用节点。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "groupName": prop("string", "可选，策略组名称，测速该组全部节点。"),
                    "nodeNames": arrayProp("string", "可选，显式指定要测速的节点名列表。"),
                    "testUrl": prop("string", "可选，自定义测速 URL。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "get_overrides",
            description: "查看全局或指定配置当前的 ConfigurationOverrides（DNS、附加规则、Sniffer、日志级别等）。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "可选，配置 UUID；省略时返回全局覆写。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "list_mitm_modules",
            description: "只读查看 MitM 引擎开关状态、已安装 Rewrite/Script 模块摘要与 Pinning 自动熔断域名（不含私钥或证书导出）。",
            riskLevel: .readOnly,
            inputSchema: schema(properties: [:], required: [])
        ),
        AIToolDescriptor(
            name: "get_mitm_script_logs",
            description: "只读查询近期已脱敏的 MitM JavaScript 脚本执行日志。",
            riskLevel: .readOnly,
            inputSchema: schema(
                properties: [
                    "limit": prop("integer", "可选，返回条数上限，默认 50，最大 200。")
                ],
                required: []
            )
        ),

        // MARK: - L1 Reversible Runtime Controls
        AIToolDescriptor(
            name: "connect_vpn",
            description: "连接 VPN；可指定 profileId 先切换配置再连接。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "可选，要连接的配置 UUID。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "disconnect_vpn",
            description: "断开当前 VPN 连接。",
            riskLevel: .runtime,
            inputSchema: schema(properties: [:], required: [])
        ),
        AIToolDescriptor(
            name: "set_traffic_mode",
            description: "切换分流模式：rule（规则）、global（全局）、direct（直连）。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "mode": enumProp(["rule", "global", "direct"], "目标分流模式。")
                ],
                required: ["mode"]
            )
        ),
        AIToolDescriptor(
            name: "select_group_member",
            description: "切换指定策略组的选中节点（支持手动组与自动组固定）。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "group": prop("string", "策略组名称。"),
                    "member": prop("string", "要选择的成员/节点名称。"),
                    "profileId": prop("string", "可选，配置 UUID；省略时使用当前活动配置。")
                ],
                required: ["group", "member"]
            )
        ),
        AIToolDescriptor(
            name: "unfix_group",
            description: "解除自动测速/故障转移策略组的手动固定，恢复自动选路。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "group": prop("string", "策略组名称。"),
                    "profileId": prop("string", "可选，配置 UUID；省略时使用当前活动配置。")
                ],
                required: ["group"]
            )
        ),
        AIToolDescriptor(
            name: "switch_profile",
            description: "切换活动配置；如果 VPN 正在运行将自动热重载。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "目标配置 UUID。")
                ],
                required: ["profileId"]
            )
        ),
        AIToolDescriptor(
            name: "flush_dns_cache",
            description: "清理运行中内核的 DNS 缓存或 Fake-IP 缓存。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "fakeIP": prop("boolean", "true 清理 Fake-IP 缓存，false 清理 DNS 缓存；默认 false。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "close_connections",
            description: "关闭指定的活跃连接，或在省略 connectionId 时关闭全部活跃连接。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "connectionId": prop("string", "可选，单个连接 ID；省略时关闭全部活跃连接。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "update_subscription",
            description: "立即更新指定或当前配置的远程订阅。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "可选，配置 UUID；省略时更新当前活动配置。")
                ],
                required: []
            )
        ),
        AIToolDescriptor(
            name: "rollback_last_ai_change",
            description: "回滚最近一次（或指定 snapshotId 的）AI 调控变更，恢复模式、策略组选择与覆写配置。",
            riskLevel: .runtime,
            inputSchema: schema(
                properties: [
                    "snapshotId": prop("string", "可选，快照 UUID；省略时回滚最近一次快照。")
                ],
                required: []
            )
        ),

        // MARK: - L2 Persistent Configuration Changes (Always Confirm)
        AIToolDescriptor(
            name: "update_overrides",
            description: "增量修改全局或指定配置的覆写项（前置/后置规则、DNS 模式、Sniffer、日志级别等）。执行前会弹出本地确认并保存回滚快照。",
            riskLevel: .persistent,
            inputSchema: schema(
                properties: [
                    "profileId": prop("string", "可选，配置 UUID；省略时修改全局覆写。"),
                    "addPrependRules": arrayProp("string", "可选，添加到前置规则列表的 Clash 规则（如 DOMAIN-SUFFIX,github.com,Proxy）。"),
                    "removePrependRules": arrayProp("string", "可选，从前置规则列表中移除的规则。"),
                    "addAppendRules": arrayProp("string", "可选，添加到后置规则列表的规则。"),
                    "removeAppendRules": arrayProp("string", "可选，从后置规则列表中移除的规则。"),
                    "dnsMode": enumProp(["fake-ip", "redir-host", "clear"], "可选，修改 DNS 模式或传 clear 清除覆写。"),
                    "sniffer": prop("boolean", "可选，开启或关闭域名嗅探 Sniffer。"),
                    "logLevel": enumProp(["debug", "info", "warning", "error", "silent", "clear"], "可选，修改内核日志级别或传 clear 清除覆写。")
                ],
                required: []
            )
        ),
    ]

    static func descriptor(named name: String) -> AIToolDescriptor? {
        catalog.first { $0.name == name }
    }

    private static func schema(properties: [String: AIJSONValue], required: [String]) -> AIJSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map(AIJSONValue.string))
        ])
    }

    private static func prop(_ type: String, _ description: String) -> AIJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> AIJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(AIJSONValue.string)),
            "description": .string(description)
        ])
    }

    private static func arrayProp(_ itemType: String, _ description: String) -> AIJSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string(itemType)]),
            "description": .string(description)
        ])
    }
}
