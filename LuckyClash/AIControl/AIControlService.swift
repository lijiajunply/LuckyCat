import Foundation
import NetworkExtension
import Observation

@Observable
@MainActor
final class AIControlService {
    static let maximumSnapshots = 20

    let vpn: PrototypeVPN
    let policy: AIControlPolicy
    let auditLog: AIControlAuditLog
    private(set) var snapshots: [AIControlSnapshot] = []
    private(set) var isExecuting = false

    @ObservationIgnored var confirmationHandler: (@MainActor (AIControlConfirmationRequest) async -> Bool)?
    @ObservationIgnored var outboundIPLookup: @Sendable () async throws -> OutboundIPReport = {
        try await OutboundIPSources.lookup()
    }
    @ObservationIgnored var serviceCheck: @Sendable (ServiceTarget) async -> ServiceAvailabilityResult = { target in
        await ServiceAvailabilityProbe.check(target)
    }

    init(
        vpn: PrototypeVPN,
        policy: AIControlPolicy? = nil,
        auditLog: AIControlAuditLog? = nil
    ) {
        self.vpn = vpn
        self.policy = policy ?? AIControlPolicy()
        self.auditLog = auditLog ?? AIControlAuditLog()
    }

    var availableTools: [AIToolDescriptor] {
        AIControlTools.catalog.filter { policy.isToolEnabled($0.name) }
    }

    func execute(_ request: AIControlRequest) async -> AIControlResponse {
        let startedAt = ContinuousClock.now
        guard let descriptor = AIControlTools.descriptor(named: request.tool) else {
            let error = AIControlError.unknownTool("未知工具：\(request.tool)")
            recordAudit(request: request, risk: .readOnly, succeeded: false, message: error.localizedDescription, startedAt: startedAt, snapshotId: nil)
            return .failure(error)
        }

        if request.source == .mcp && !policy.isMCPEnabled {
            let error = AIControlError.disabled("LuckyClash 尚未开启外部 AI 调控服务，请在设置中开启。")
            recordAudit(request: request, risk: descriptor.riskLevel, succeeded: false, message: error.localizedDescription, startedAt: startedAt, snapshotId: nil)
            return .failure(error)
        }

        guard policy.isToolEnabled(descriptor.name) else {
            let error = AIControlError.disabled("工具 \(descriptor.name) 已在权限设置中禁用。")
            recordAudit(request: request, risk: descriptor.riskLevel, succeeded: false, message: error.localizedDescription, startedAt: startedAt, snapshotId: nil)
            return .failure(error)
        }

        if isExecuting {
            let error = AIControlError.busy("另一条 AI 调控指令正在执行，请稍后重试。")
            recordAudit(request: request, risk: descriptor.riskLevel, succeeded: false, message: error.localizedDescription, startedAt: startedAt, snapshotId: nil)
            return .failure(error)
        }

        isExecuting = true
        defer { isExecuting = false }

        do {
            let (payload, snapshotId) = try await dispatch(descriptor: descriptor, request: request)
            recordAudit(
                request: request,
                risk: descriptor.riskLevel,
                succeeded: true,
                message: "执行成功",
                startedAt: startedAt,
                snapshotId: snapshotId
            )
            return .success(payload, snapshotId: snapshotId)
        } catch let error as AIControlError {
            recordAudit(
                request: request,
                risk: descriptor.riskLevel,
                succeeded: false,
                message: error.localizedDescription,
                startedAt: startedAt,
                snapshotId: nil
            )
            return .failure(error)
        } catch {
            let wrapped = AIControlError.executionFailed(error.localizedDescription)
            recordAudit(
                request: request,
                risk: descriptor.riskLevel,
                succeeded: false,
                message: wrapped.localizedDescription,
                startedAt: startedAt,
                snapshotId: nil
            )
            return .failure(wrapped)
        }
    }

    // MARK: - Dispatch

    private func dispatch(
        descriptor: AIToolDescriptor,
        request: AIControlRequest
    ) async throws -> (AIJSONValue, UUID?) {
        let args = request.arguments
        switch descriptor.name {
        // L0 Read-only
        case "get_vpn_status":
            return (await handleGetVPNStatus(), nil)
        case "list_profiles":
            return (handleListProfiles(), nil)
        case "list_strategy_groups":
            return (try await handleListStrategyGroups(args), nil)
        case "get_active_connections":
            return (handleGetActiveConnections(args), nil)
        case "get_closed_requests":
            return (handleGetClosedRequests(args), nil)
        case "get_recent_logs":
            return (handleGetRecentLogs(args), nil)
        case "query_rules":
            return (try await handleQueryRules(args), nil)
        case "diagnose_dns":
            return (try await handleDiagnoseDNS(args), nil)
        case "check_outbound_ip":
            return (try await handleCheckOutboundIP(), nil)
        case "check_service_availability":
            return (await handleCheckServiceAvailability(args), nil)
        case "test_node_latency":
            return (try await handleTestNodeLatency(args), nil)
        case "get_overrides":
            return (try handleGetOverrides(args), nil)
        case "list_mitm_modules":
            return (handleListMitMModules(), nil)
        case "get_mitm_script_logs":
            return (handleGetMitMScriptLogs(args), nil)

        // L1 Runtime
        case "connect_vpn":
            try await confirmIfNeeded(descriptor: descriptor, request: request, title: "连接 VPN", summary: "允许 AI 启动 VPN 连接", diffLines: [])
            return try await handleConnectVPN(args)
        case "disconnect_vpn":
            try await confirmIfNeeded(descriptor: descriptor, request: request, title: "断开 VPN", summary: "允许 AI 断开当前 VPN 连接", diffLines: [])
            return try await handleDisconnectVPN()
        case "set_traffic_mode":
            let modeText = try requireString(args, "mode")
            guard let mode = TrafficMode(rawValue: modeText) else {
                throw AIControlError.invalidArguments("不支持的分流模式：\(modeText)，可选 rule / global / direct。")
            }
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: "切换分流模式",
                summary: "将分流模式从 \(vpn.library.trafficMode.rawValue) 切换为 \(mode.rawValue)",
                diffLines: ["mode: \(vpn.library.trafficMode.rawValue) -> \(mode.rawValue)"]
            )
            return try await handleSetTrafficMode(mode)
        case "select_group_member":
            let groupName = try requireString(args, "group")
            let member = try requireString(args, "member")
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: "切换策略组节点",
                summary: "将策略组「\(groupName)」切换至「\(member)」",
                diffLines: ["\(groupName) -> \(member)"]
            )
            return try await handleSelectGroupMember(args, groupName: groupName, member: member)
        case "unfix_group":
            let groupName = try requireString(args, "group")
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: "解除自动组固定",
                summary: "恢复策略组「\(groupName)」的自动选路",
                diffLines: ["unfix: \(groupName)"]
            )
            return try await handleUnfixGroup(args, groupName: groupName)
        case "switch_profile":
            let profile = try resolveProfile(from: args, required: true)
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: "切换活动配置",
                summary: "将活动配置切换为「\(profile.name)」",
                diffLines: ["profile -> \(profile.name) (\(profile.id.uuidString))"]
            )
            return try await handleSwitchProfile(profile)
        case "flush_dns_cache":
            let fakeIP = args["fakeIP"]?.boolValue ?? false
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: fakeIP ? "清理 Fake-IP 缓存" : "清理 DNS 缓存",
                summary: fakeIP ? "清理运行中内核的 Fake-IP 映射缓存" : "清理运行中内核的 DNS 解析缓存",
                diffLines: []
            )
            return try await handleFlushDNSCache(fakeIP: fakeIP)
        case "close_connections":
            let connectionId = args["connectionId"]?.stringValue
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: connectionId == nil ? "关闭全部活跃连接" : "关闭指定连接",
                summary: connectionId.map { "关闭连接 \($0)" } ?? "关闭当前所有活跃网络连接",
                diffLines: []
            )
            return try await handleCloseConnections(connectionId: connectionId)
        case "update_subscription":
            let profile = try resolveProfile(from: args, required: false)
            try await confirmIfNeeded(
                descriptor: descriptor,
                request: request,
                title: "更新订阅",
                summary: "拉取最新远程订阅：\(profile.name)",
                diffLines: []
            )
            return try await handleUpdateSubscription(profile)
        case "rollback_last_ai_change":
            let targetID = args["snapshotId"]?.stringValue.flatMap(UUID.init(uuidString:))
            return try await handleRollback(snapshotID: targetID)

        // L2 Persistent
        case "update_overrides":
            return try await handleUpdateOverrides(descriptor: descriptor, request: request)

        default:
            throw AIControlError.unknownTool("未实现的工具：\(descriptor.name)")
        }
    }

    private func handleListMitMModules() -> AIJSONValue {
        let modulesPayload: [AIJSONValue] = vpn.mitm.modules.map { mod in
            .object([
                "id": .string(mod.id.uuidString),
                "name": .string(mod.name),
                "version": mod.version.map(AIJSONValue.string) ?? .null,
                "enabled": .bool(mod.enabled),
                "ruleCount": .int(mod.parsedSummary.ruleCount),
                "urlRewriteCount": .int(mod.parsedSummary.urlRewriteCount),
                "headerRewriteCount": .int(mod.parsedSummary.headerRewriteCount),
                "mapLocalCount": .int(mod.parsedSummary.mapLocalCount),
                "scriptCount": .int(mod.parsedSummary.scriptCount),
                "mitmHostCount": .int(mod.parsedSummary.mitmHostCount),
            ])
        }
        return .object([
            "mitmEnabled": .bool(vpn.mitm.configuration.enabled),
            "captureTraffic": .bool(vpn.mitm.configuration.captureTraffic),
            "caTrusted": .bool(vpn.mitm.caTrustStatus.isTrusted),
            "pinningBypassedHosts": .array(vpn.mitm.configuration.pinningBypassedHosts.map(AIJSONValue.string)),
            "modules": .array(modulesPayload),
        ])
    }

    private func handleGetMitMScriptLogs(_ args: [String: AIJSONValue]) -> AIJSONValue {
        let limit = min(max(args["limit"]?.intValue ?? 50, 1), 200)
        let entries: [AIJSONValue] = vpn.mitm.scriptLogs.prefix(limit).map { entry in
            .object([
                "timestamp": .string(entry.timestamp.formatted(.iso8601)),
                "moduleName": .string(entry.moduleName),
                "scriptName": .string(entry.scriptName),
                "level": .string(entry.level),
                "message": .string(AIRedactor.redactLogPayload(entry.message, strict: policy.strictRedaction)),
            ])
        }
        return .object([
            "count": .int(entries.count),
            "logs": .array(entries),
        ])
    }

    // MARK: - L0 Handlers

    private func handleGetVPNStatus() async -> AIJSONValue {
        await vpn.updateStatus()
        var obj: [String: AIJSONValue] = [
            "status": .string(statusName(vpn.status)),
            "isActive": .bool(vpn.isActive),
            "mode": .string(vpn.library.trafficMode.rawValue),
            "busy": .bool(vpn.busy),
            "switchingProfile": .bool(vpn.switchingProfile),
            "downloadRateBps": .int(Int(clamping: vpn.network.downloadRate)),
            "uploadRateBps": .int(Int(clamping: vpn.network.uploadRate)),
            "downloadTotalBytes": .int(Int(clamping: vpn.network.downloadTotal)),
            "uploadTotalBytes": .int(Int(clamping: vpn.network.uploadTotal)),
            "activeConnectionCount": .int(vpn.network.connections.count),
            "snapshotCount": .int(snapshots.count)
        ]
        if let memory = vpn.network.memoryFootprint {
            obj["memoryBytes"] = .int(Int(clamping: memory))
        }
        if let profile = vpn.library.selectedProfile {
            obj["activeProfile"] = .object([
                "id": .string(profile.id.uuidString),
                "name": .string(profile.name),
                "engine": .string(profile.resolvedEngine.rawValue),
                "globalTarget": profile.globalTarget.map(AIJSONValue.string) ?? .null
            ])
        } else {
            obj["activeProfile"] = .null
        }
        return .object(obj)
    }

    private func handleListProfiles() -> AIJSONValue {
        let items: [AIJSONValue] = vpn.library.profiles.map { profile in
            var dict: [String: AIJSONValue] = [
                "id": .string(profile.id.uuidString),
                "name": .string(profile.name),
                "isSelected": .bool(profile.id == vpn.library.selectedProfileID),
                "engine": .string(profile.resolvedEngine.rawValue),
                "nodeCount": .int(profile.nodes.count),
                "groupCount": .int(profile.clashGroups?.count ?? 0),
                "hasSubscription": .bool(profile.sourceURL != nil),
                "autoUpdate": .bool(profile.autoUpdateEnabled),
                "hasOverrides": .bool(profile.overrides != nil)
            ]
            if let redacted = AIRedactor.redactSubscriptionURL(profile.sourceURL) {
                dict["sourceURL"] = .string(redacted)
            }
            if let lastUpdated = profile.subscription?.lastUpdated {
                dict["lastUpdated"] = .string(ISO8601DateFormatter().string(from: lastUpdated))
            }
            return .object(dict)
        }
        return .object([
            "selectedProfileId": vpn.library.selectedProfileID.map { .string($0.uuidString) } ?? .null,
            "count": .int(items.count),
            "profiles": .array(items)
        ])
    }

    private func handleListStrategyGroups(_ args: [String: AIJSONValue]) async throws -> AIJSONValue {
        let profile = try resolveProfile(from: args, required: false)
        if vpn.status == .connected, profile.id == vpn.library.selectedProfileID {
            await vpn.refreshLiveGroups()
        }
        let delays = vpn.latencyDelays(profileID: profile.id)
        let groups = profile.clashGroups ?? []
        let items: [AIJSONValue] = groups.map { group in
            let members = vpn.members(for: group, profileID: profile.id)
            let liveState = vpn.liveGroups[group.name]
            var delayObject: [String: AIJSONValue] = [:]
            for member in members {
                if let value = delays[member] {
                    delayObject[member] = .int(value)
                }
            }
            return .object([
                "name": .string(group.name),
                "type": .string(group.type),
                "isSelectable": .bool(group.isSelectable),
                "canPin": .bool(group.canPin),
                "selected": vpn.selectedMember(in: group.name, profile: profile).map(AIJSONValue.string) ?? .null,
                "fixed": (liveState?.fixed ?? vpn.fixedMember(in: group.name, profile: profile)).map(AIJSONValue.string) ?? .null,
                "liveNow": liveState?.now.map(AIJSONValue.string) ?? .null,
                "members": .array(members.map(AIJSONValue.string)),
                "delaysMs": .object(delayObject)
            ])
        }
        return .object([
            "profileId": .string(profile.id.uuidString),
            "profileName": .string(profile.name),
            "count": .int(items.count),
            "groups": .array(items)
        ])
    }

    private func handleGetActiveConnections(_ args: [String: AIJSONValue]) -> AIJSONValue {
        let filter = args["hostFilter"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = min(max(args["limit"]?.intValue ?? 50, 1), 200)
        let strict = policy.strictRedaction

        let filtered = vpn.network.connections.filter { conn in
            guard let filter, !filter.isEmpty else { return true }
            return conn.destinationName.lowercased().contains(filter)
                || conn.metadata.destinationIP.lowercased().contains(filter)
                || conn.outboundName.lowercased().contains(filter)
        }

        let items: [AIJSONValue] = filtered.prefix(limit).map { conn in
            .object([
                "id": .string(conn.id),
                "host": .string(conn.destinationName),
                "destinationPort": .string(conn.metadata.destinationPort),
                "network": .string(conn.metadata.network),
                "rule": .string(conn.ruleSummary),
                "outbound": .string(conn.outboundName),
                "chains": .array(conn.chains.map(AIJSONValue.string)),
                "uploadBytes": .int(Int(clamping: conn.upload)),
                "downloadBytes": .int(Int(clamping: conn.download)),
                "process": .string(conn.metadata.process),
                "processPath": .string(AIRedactor.redactProcessPath(conn.metadata.processPath, strict: strict)),
                "sourceIP": .string(AIRedactor.redactSourceIP(conn.metadata.sourceIP, strict: strict))
            ])
        }
        return .object([
            "total": .int(filtered.count),
            "returned": .int(items.count),
            "connections": .array(items)
        ])
    }

    private func handleGetClosedRequests(_ args: [String: AIJSONValue]) -> AIJSONValue {
        let filter = args["hostFilter"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = min(max(args["limit"]?.intValue ?? 50, 1), 200)
        let formatter = ISO8601DateFormatter()

        let filtered = vpn.network.requests.filter { req in
            guard let filter, !filter.isEmpty else { return true }
            return req.connection.destinationName.lowercased().contains(filter)
                || req.connection.outboundName.lowercased().contains(filter)
        }

        let items: [AIJSONValue] = filtered.prefix(limit).map { req in
            .object([
                "id": .string(req.id),
                "host": .string(req.connection.destinationName),
                "rule": .string(req.connection.ruleSummary),
                "outbound": .string(req.connection.outboundName),
                "uploadBytes": .int(Int(clamping: req.connection.upload)),
                "downloadBytes": .int(Int(clamping: req.connection.download)),
                "closedAt": .string(formatter.string(from: req.closedAt))
            ])
        }
        return .object([
            "total": .int(filtered.count),
            "returned": .int(items.count),
            "requests": .array(items)
        ])
    }

    private func handleGetRecentLogs(_ args: [String: AIJSONValue]) -> AIJSONValue {
        let levelFilter = args["level"]?.stringValue?.lowercased()
        let keyword = args["keyword"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = min(max(args["limit"]?.intValue ?? 80, 1), 300)
        let strict = policy.strictRedaction
        let formatter = ISO8601DateFormatter()

        let filtered = vpn.network.logs.filter { entry in
            if let levelFilter, !levelFilter.isEmpty, entry.level.rawValue != levelFilter {
                return false
            }
            if let keyword, !keyword.isEmpty, !entry.payload.lowercased().contains(keyword) {
                return false
            }
            return true
        }

        let items: [AIJSONValue] = filtered.suffix(limit).map { entry in
            .object([
                "time": .string(formatter.string(from: entry.date)),
                "level": .string(entry.level.rawValue),
                "payload": .string(AIRedactor.redactLogPayload(entry.payload, strict: strict))
            ])
        }
        return .object([
            "total": .int(filtered.count),
            "returned": .int(items.count),
            "logs": .array(items)
        ])
    }

    private func handleQueryRules(_ args: [String: AIJSONValue]) async throws -> AIJSONValue {
        guard vpn.status == .connected else {
            throw AIControlError.notConnected("VPN 尚未连接，无法查询运行中内核的规则。")
        }
        let hitsOnly = args["hitsOnly"]?.boolValue ?? false
        let offset = max(args["offset"]?.intValue ?? 0, 0)
        let limit = min(max(args["limit"]?.intValue ?? 50, 1), 200)
        let page = try await vpn.live.rules(offset: offset, limit: limit, types: "", hits: hitsOnly)
        let items: [AIJSONValue] = page.rules.map { rule in
            var obj: [String: AIJSONValue] = [
                "index": .int(rule.index),
                "type": .string(rule.type),
                "summary": .string(rule.summary)
            ]
            if let payload = rule.payload { obj["payload"] = .string(payload) }
            if let proxy = rule.proxy ?? rule.target { obj["proxy"] = .string(proxy) }
            if let hits = rule.extra?.hitCount { obj["hitCount"] = .int(Int(clamping: hits)) }
            return .object(obj)
        }
        return .object([
            "total": .int(page.total),
            "returned": .int(items.count),
            "rules": .array(items)
        ])
    }

    private func handleDiagnoseDNS(_ args: [String: AIJSONValue]) async throws -> AIJSONValue {
        guard vpn.status == .connected else {
            throw AIControlError.notConnected("VPN 尚未连接，无法执行内核 DNS 诊断。")
        }
        let domain = try requireString(args, "domain")
        let recordType = (args["recordType"]?.stringValue ?? "A").uppercased()
        let (answer, raw) = try await vpn.live.diagnoseDNS(name: domain, type: recordType)
        return .object([
            "domain": .string(domain),
            "recordType": .string(recordType),
            "answer": .string(answer),
            "raw": .string(raw)
        ])
    }

    private func handleCheckOutboundIP() async throws -> AIJSONValue {
        let report = try await outboundIPLookup()
        return .object([
            "ip": .string(report.ip),
            "countryCode": report.countryCode.map(AIJSONValue.string) ?? .null,
            "country": .string(report.countryName),
            "kind": .string(report.kind.rawValue),
            "quality": .string(report.quality.rawValue),
            "organization": report.organization.map(AIJSONValue.string) ?? .null,
            "asn": report.asn.map(AIJSONValue.int) ?? .null,
            "flags": .array(report.flags.map(AIJSONValue.string)),
            "source": .string(report.source)
        ])
    }

    private func handleCheckServiceAvailability(_ args: [String: AIJSONValue]) async -> AIJSONValue {
        let requestedNames = args["targets"]?.stringArrayValue
        let targets: [ServiceTarget]
        if let requestedNames, !requestedNames.isEmpty {
            targets = ServiceTarget.allCases.filter { target in
                requestedNames.contains {
                    $0.caseInsensitiveCompare(target.rawValue) == .orderedSame
                        || $0.caseInsensitiveCompare(target.displayName) == .orderedSame
                }
            }
        } else {
            targets = ServiceTarget.allCases
        }

        let probe = serviceCheck
        let results = await withTaskGroup(of: ServiceAvailabilityResult.self) { group in
            for target in targets {
                group.addTask { await probe(target) }
            }
            var collected: [ServiceAvailabilityResult] = []
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.target.rawValue < $1.target.rawValue }
        }

        let items: [AIJSONValue] = results.map { item in
            let statusText: String = switch item.status {
            case .reachable: "reachable"
            case .challenged: "challenged"
            case .restricted: "restricted"
            case .unavailable: "unavailable"
            case .unknown: "unknown"
            }
            return .object([
                "target": .string(item.target.rawValue),
                "displayName": .string(item.target.displayName),
                "status": .string(statusText),
                "latencyMs": item.latency.map(AIJSONValue.int) ?? .null,
                "region": item.region.map(AIJSONValue.string) ?? .null,
                "detail": item.detail.map(AIJSONValue.string) ?? .null
            ])
        }
        return .object([
            "count": .int(items.count),
            "results": .array(items)
        ])
    }

    private func handleTestNodeLatency(_ args: [String: AIJSONValue]) async throws -> AIJSONValue {
        guard let profile = vpn.library.selectedProfile else {
            throw AIControlError.notFound("当前没有选中的配置。")
        }
        let testURL = args["testUrl"]?.stringValue
        var nodeNames = args["nodeNames"]?.stringArrayValue
        if nodeNames == nil, let groupName = args["groupName"]?.stringValue {
            guard let group = profile.clashGroups?.first(where: { $0.name == groupName }) else {
                throw AIControlError.notFound("找不到策略组：\(groupName)")
            }
            nodeNames = vpn.members(for: group, profileID: profile.id)
        }

        await vpn.testLatency(nodeNames: nodeNames, testURL: testURL)
        let delays = vpn.latencyDelays(profileID: profile.id, testURL: testURL)
        let scopedNames = nodeNames ?? Array(delays.keys)
        var filtered: [String: AIJSONValue] = [:]
        var fastest: (name: String, delay: Int)?
        for name in scopedNames {
            if let delay = delays[name] {
                filtered[name] = .int(delay)
                if delay > 0, fastest == nil || delay < fastest!.delay {
                    fastest = (name, delay)
                }
            }
        }
        return .object([
            "profileId": .string(profile.id.uuidString),
            "testedCount": .int(filtered.count),
            "delaysMs": .object(filtered),
            "fastestNode": fastest.map { .object(["name": .string($0.name), "delayMs": .int($0.delay)]) } ?? .null
        ])
    }

    private func handleGetOverrides(_ args: [String: AIJSONValue]) throws -> AIJSONValue {
        let overrides: ConfigurationOverrides
        let scope: String
        if args["profileId"] != nil {
            let profile = try resolveProfile(from: args, required: true)
            overrides = profile.overrides ?? .empty
            scope = "profile:\(profile.id.uuidString)"
        } else {
            overrides = vpn.library.overrides ?? .empty
            scope = "global"
        }
        return .object([
            "scope": .string(scope),
            "overrides": encodeOverrides(overrides)
        ])
    }

    // MARK: - L1 Handlers

    private func handleConnectVPN(_ args: [String: AIJSONValue]) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        if args["profileId"] != nil {
            let profile = try resolveProfile(from: args, required: true)
            if vpn.library.selectedProfileID != profile.id {
                vpn.select(profileID: profile.id)
                try await waitForRouteChange()
            }
        }
        guard vpn.library.selectedProfile != nil else {
            throw AIControlError.notFound("请先在 LuckyClash 中选择配置。")
        }
        let snapshot = captureSnapshot(tool: "connect_vpn", summary: "连接 VPN")
        if vpn.status != .connected {
            await vpn.connect()
            try await waitForConnection()
        }
        return (await handleGetVPNStatus(), snapshot.id)
    }

    private func handleDisconnectVPN() async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        let snapshot = captureSnapshot(tool: "disconnect_vpn", summary: "断开 VPN")
        if vpn.isActive {
            vpn.disconnect()
            try await waitForDisconnection()
        }
        return (await handleGetVPNStatus(), snapshot.id)
    }

    private func handleSetTrafficMode(_ mode: TrafficMode) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        guard vpn.library.selectedProfile != nil else {
            throw AIControlError.notFound("请先选择配置。")
        }
        let previous = vpn.library.trafficMode
        let snapshot = captureSnapshot(tool: "set_traffic_mode", summary: "分流模式 \(previous.rawValue) -> \(mode.rawValue)")
        vpn.setMode(mode)
        try await waitForRouteChange()
        return (.object([
            "previousMode": .string(previous.rawValue),
            "currentMode": .string(vpn.library.trafficMode.rawValue)
        ]), snapshot.id)
    }

    private func handleSelectGroupMember(
        _ args: [String: AIJSONValue],
        groupName: String,
        member: String
    ) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        let profile = try resolveProfile(from: args, required: false)
        guard let group = profile.clashGroups?.first(where: { $0.name == groupName }) else {
            throw AIControlError.notFound("找不到策略组：\(groupName)")
        }
        guard group.isSelectable || group.canPin else {
            throw AIControlError.invalidArguments("策略组「\(groupName)」不支持手动切换。")
        }
        let members = vpn.members(for: group, profileID: profile.id)
        guard members.contains(member) else {
            throw AIControlError.notFound("策略组「\(groupName)」中不存在成员「\(member)」。")
        }
        guard vpn.canSwitchNodes(for: profile.id) else {
            throw AIControlError.busy("当前状态无法切换节点，请稍后重试。")
        }
        let previous = vpn.selectedMember(in: groupName, profile: profile)
        let snapshot = captureSnapshot(tool: "select_group_member", summary: "\(groupName): \(previous ?? "auto") -> \(member)")
        vpn.selectMember(profileID: profile.id, group: group, member: member)
        try await waitForRouteChange()
        return (.object([
            "profileId": .string(profile.id.uuidString),
            "group": .string(groupName),
            "previousMember": previous.map(AIJSONValue.string) ?? .null,
            "currentMember": .string(member)
        ]), snapshot.id)
    }

    private func handleUnfixGroup(_ args: [String: AIJSONValue], groupName: String) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        let profile = try resolveProfile(from: args, required: false)
        guard let group = profile.clashGroups?.first(where: { $0.name == groupName }), group.canPin else {
            throw AIControlError.notFound("找不到可解除固定的自动策略组：\(groupName)")
        }
        let snapshot = captureSnapshot(tool: "unfix_group", summary: "解除固定：\(groupName)")
        vpn.unfixGroup(profileID: profile.id, group: group)
        try await waitForRouteChange()
        return (.object([
            "profileId": .string(profile.id.uuidString),
            "group": .string(groupName),
            "unfixed": .bool(true)
        ]), snapshot.id)
    }

    private func handleSwitchProfile(_ profile: Profile) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        guard vpn.canSelectProfile else {
            throw AIControlError.busy("当前状态无法切换配置。")
        }
        let previousID = vpn.library.selectedProfileID
        let snapshot = captureSnapshot(tool: "switch_profile", summary: "切换配置 -> \(profile.name)")
        vpn.select(profileID: profile.id)
        try await waitForRouteChange()
        return (.object([
            "previousProfileId": previousID.map { .string($0.uuidString) } ?? .null,
            "currentProfileId": .string(profile.id.uuidString),
            "currentProfileName": .string(profile.name)
        ]), snapshot.id)
    }

    private func handleFlushDNSCache(fakeIP: Bool) async throws -> (AIJSONValue, UUID?) {
        guard vpn.status == .connected else {
            throw AIControlError.notConnected("VPN 尚未连接，无法清理 DNS 缓存。")
        }
        try await vpn.live.flushDNSCache(fakeIP: fakeIP)
        return (.object([
            "flushed": .bool(true),
            "fakeIP": .bool(fakeIP)
        ]), nil)
    }

    private func handleCloseConnections(connectionId: String?) async throws -> (AIJSONValue, UUID?) {
        guard vpn.status == .connected else {
            throw AIControlError.notConnected("VPN 尚未连接。")
        }
        if let connectionId, !connectionId.isEmpty {
            await vpn.network.closeConnection(connectionId)
            return (.object(["closed": .string(connectionId)]), nil)
        } else {
            await vpn.network.closeAllConnections()
            return (.object(["closed": .string("all")]), nil)
        }
    }

    private func handleUpdateSubscription(_ profile: Profile) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        guard profile.sourceURL != nil else {
            throw AIControlError.invalidArguments("配置「\(profile.name)」不是远程订阅配置。")
        }
        guard vpn.canUpdateProfile(profile.id) else {
            throw AIControlError.busy("当前状态无法更新该订阅。")
        }
        await vpn.update(profile, showSuccess: false)
        if let errorMessage = vpn.message, !errorMessage.isEmpty {
            throw AIControlError.executionFailed(errorMessage)
        }
        return (.object([
            "profileId": .string(profile.id.uuidString),
            "profileName": .string(profile.name),
            "updated": .bool(true)
        ]), nil)
    }

    // MARK: - L2 Handler

    private func handleUpdateOverrides(
        descriptor: AIToolDescriptor,
        request: AIControlRequest
    ) async throws -> (AIJSONValue, UUID?) {
        try await waitUntilReady()
        let args = request.arguments
        let targetProfile: Profile? = args["profileId"] != nil ? try resolveProfile(from: args, required: true) : nil
        var updated = targetProfile?.overrides ?? vpn.library.overrides ?? .empty
        let original = updated
        var diffLines: [String] = []

        if let addPrepend = args["addPrependRules"]?.stringArrayValue {
            for rule in addPrepend.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }) {
                if !updated.prependRules.contains(rule) {
                    updated.prependRules.append(rule)
                    diffLines.append("+ prependRule: \(rule)")
                }
            }
        }
        if let removePrepend = args["removePrependRules"]?.stringArrayValue {
            let removeSet = Set(removePrepend)
            for rule in updated.prependRules where removeSet.contains(rule) {
                diffLines.append("- prependRule: \(rule)")
            }
            updated.prependRules.removeAll { removeSet.contains($0) }
        }
        if let addAppend = args["addAppendRules"]?.stringArrayValue {
            for rule in addAppend.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }) {
                if !updated.appendRules.contains(rule) {
                    updated.appendRules.append(rule)
                    diffLines.append("+ appendRule: \(rule)")
                }
            }
        }
        if let removeAppend = args["removeAppendRules"]?.stringArrayValue {
            let removeSet = Set(removeAppend)
            for rule in updated.appendRules where removeSet.contains(rule) {
                diffLines.append("- appendRule: \(rule)")
            }
            updated.appendRules.removeAll { removeSet.contains($0) }
        }
        if let dnsModeRaw = args["dnsMode"]?.stringValue {
            if dnsModeRaw == "clear" {
                if updated.dnsMode != nil {
                    diffLines.append("~ dnsMode: \(updated.dnsMode!.rawValue) -> nil")
                    updated.dnsMode = nil
                }
            } else if let mode = ConfigurationOverrides.DNSMode(rawValue: dnsModeRaw) {
                if updated.dnsMode != mode {
                    diffLines.append("~ dnsMode: \(updated.dnsMode?.rawValue ?? "nil") -> \(mode.rawValue)")
                    updated.dnsMode = mode
                }
            } else {
                throw AIControlError.invalidArguments("不支持的 dnsMode：\(dnsModeRaw)")
            }
        }
        if let sniffer = args["sniffer"]?.boolValue, updated.sniffer != sniffer {
            diffLines.append("~ sniffer: \(updated.sniffer.map(String.init) ?? "nil") -> \(sniffer)")
            updated.sniffer = sniffer
        }
        if let logLevel = args["logLevel"]?.stringValue {
            if logLevel == "clear" {
                if updated.logLevel != nil {
                    diffLines.append("~ logLevel: \(updated.logLevel!) -> nil")
                    updated.logLevel = nil
                }
            } else {
                let valid = ["debug", "info", "warning", "error", "silent"]
                guard valid.contains(logLevel) else {
                    throw AIControlError.invalidArguments("不支持的 logLevel：\(logLevel)")
                }
                if updated.logLevel != logLevel {
                    diffLines.append("~ logLevel: \(updated.logLevel ?? "nil") -> \(logLevel)")
                    updated.logLevel = logLevel
                }
            }
        }

        guard updated != original else {
            return (.object([
                "changed": .bool(false),
                "overrides": encodeOverrides(updated)
            ]), nil)
        }

        let scopeLabel = targetProfile.map { "配置「\($0.name)」覆写" } ?? "全局覆写"
        try await confirmIfNeeded(
            descriptor: descriptor,
            request: request,
            title: "修改\(scopeLabel)",
            summary: "AI 请求修改\(scopeLabel)（共 \(diffLines.count) 项变更）",
            diffLines: diffLines
        )

        let snapshot = captureSnapshot(tool: "update_overrides", summary: "修改\(scopeLabel)：\(diffLines.count) 项")
        try await vpn.saveOverrides(updated, profileID: targetProfile?.id)
        try await waitForRouteChange()
        return (.object([
            "changed": .bool(true),
            "scope": .string(targetProfile.map { "profile:\($0.id.uuidString)" } ?? "global"),
            "diff": .array(diffLines.map(AIJSONValue.string)),
            "overrides": encodeOverrides(updated)
        ]), snapshot.id)
    }

    // MARK: - Rollback

    @discardableResult
    func rollback(snapshotID: UUID? = nil) async throws -> AIControlSnapshot {
        try await waitUntilReady()
        let snapshot: AIControlSnapshot
        if let snapshotID {
            guard let found = snapshots.first(where: { $0.id == snapshotID }) else {
                throw AIControlError.notFound("找不到指定的回滚快照：\(snapshotID.uuidString)")
            }
            snapshot = found
        } else {
            guard let latest = snapshots.first else {
                throw AIControlError.notFound("当前没有可回滚的 AI 变更快照。")
            }
            snapshot = latest
        }

        // Restore global overrides
        let desiredGlobal = snapshot.globalOverrides ?? .empty
        if (vpn.library.overrides ?? .empty) != desiredGlobal {
            try await vpn.saveOverrides(desiredGlobal, profileID: nil)
        }

        // Restore per-profile overrides
        for profile in vpn.library.profiles {
            let had = snapshot.profileHadOverrides[profile.id] ?? false
            let desired = had ? (snapshot.profileOverrides[profile.id] ?? .empty) : .empty
            if (profile.overrides ?? .empty) != desired {
                try await vpn.saveOverrides(desired, profileID: profile.id)
            }
        }

        // Restore selected profile
        if let previousProfileID = snapshot.selectedProfileID,
           vpn.library.selectedProfileID != previousProfileID,
           vpn.library.profiles.contains(where: { $0.id == previousProfileID }) {
            vpn.select(profileID: previousProfileID)
            try await waitForRouteChange()
        }

        // Restore traffic mode
        if vpn.library.trafficMode != snapshot.mode, vpn.library.selectedProfile != nil {
            vpn.setMode(snapshot.mode)
            try await waitForRouteChange()
        }

        // Restore group selections
        if let activeProfile = vpn.library.selectedProfile,
           let savedSelections = snapshot.groupSelections[activeProfile.id],
           let groups = activeProfile.clashGroups {
            for group in groups {
                let current = vpn.selectedMember(in: group.name, profile: activeProfile)
                let saved = savedSelections[group.name]
                if saved != current {
                    if let saved, vpn.members(for: group, profileID: activeProfile.id).contains(saved) {
                        vpn.selectMember(profileID: activeProfile.id, group: group, member: saved)
                        try await waitForRouteChange()
                    } else if saved == nil, group.canPin {
                        vpn.unfixGroup(profileID: activeProfile.id, group: group)
                        try await waitForRouteChange()
                    }
                }
            }
        }

        snapshots.removeAll { $0.id == snapshot.id }
        return snapshot
    }

    private func handleRollback(snapshotID: UUID?) async throws -> (AIJSONValue, UUID?) {
        let restored = try await rollback(snapshotID: snapshotID)
        return (.object([
            "rolledBack": .bool(true),
            "snapshotId": .string(restored.id.uuidString),
            "triggerTool": .string(restored.triggerTool),
            "summary": .string(restored.summary)
        ]), nil)
    }

    // MARK: - Helpers

    private func captureSnapshot(tool: String, summary: String) -> AIControlSnapshot {
        let snapshot = AIControlSnapshot.capture(vpn: vpn, triggerTool: tool, summary: summary)
        snapshots.insert(snapshot, at: 0)
        if snapshots.count > Self.maximumSnapshots {
            snapshots = Array(snapshots.prefix(Self.maximumSnapshots))
        }
        return snapshot
    }

    private func confirmIfNeeded(
        descriptor: AIToolDescriptor,
        request: AIControlRequest,
        title: String,
        summary: String,
        diffLines: [String]
    ) async throws {
        guard policy.requiresConfirmation(for: descriptor.riskLevel, source: request.source) else {
            return
        }
        guard let handler = confirmationHandler else {
            throw AIControlError.denied("该操作需要用户在应用界面确认，但当前未配置确认处理器。")
        }
        let allowed = await handler(AIControlConfirmationRequest(
            tool: descriptor.name,
            riskLevel: descriptor.riskLevel,
            title: title,
            summary: summary,
            diffLines: diffLines,
            source: request.source,
            clientInfo: request.clientInfo
        ))
        guard allowed else {
            throw AIControlError.denied("用户拒绝了此次 AI 操作：\(title)")
        }
    }

    private func resolveProfile(from args: [String: AIJSONValue], required: Bool) throws -> Profile {
        if let rawID = args["profileId"]?.stringValue, !rawID.isEmpty {
            guard let uuid = UUID(uuidString: rawID) else {
                throw AIControlError.invalidArguments("无效的 profileId：\(rawID)")
            }
            guard let profile = vpn.library.profiles.first(where: { $0.id == uuid }) else {
                throw AIControlError.notFound("找不到配置：\(rawID)")
            }
            return profile
        }
        if required {
            throw AIControlError.invalidArguments("缺少必填参数：profileId")
        }
        guard let selected = vpn.library.selectedProfile else {
            throw AIControlError.notFound("当前没有选中的配置。")
        }
        return selected
    }

    private func requireString(_ args: [String: AIJSONValue], _ key: String) throws -> String {
        guard let value = args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw AIControlError.invalidArguments("缺少必填参数：\(key)")
        }
        return value
    }

    private func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while vpn.busy || vpn.switchingProfile {
            guard ContinuousClock.now < deadline else {
                throw AIControlError.busy("应用正在处理其他 VPN 操作，请稍后重试。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func waitForRouteChange() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while vpn.routeChangesInFlight > 0 || vpn.busy || vpn.switchingProfile {
            guard ContinuousClock.now < deadline else {
                throw AIControlError.executionFailed("路由变更超时，请查看应用状态。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func waitForConnection() async throws {
        let deadline = ContinuousClock.now + .seconds(35)
        while ContinuousClock.now < deadline {
            await vpn.updateStatus()
            if vpn.status == .connected { return }
            if !vpn.isActive {
                throw AIControlError.executionFailed(vpn.message ?? "VPN 未能连接。")
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AIControlError.executionFailed(vpn.message ?? "VPN 连接超时。")
    }

    private func waitForDisconnection() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while vpn.isActive && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            await vpn.updateStatus()
        }
        if vpn.isActive {
            throw AIControlError.executionFailed(vpn.message ?? "VPN 断开超时。")
        }
    }

    private func encodeOverrides(_ overrides: ConfigurationOverrides) -> AIJSONValue {
        .object([
            "dnsMode": overrides.dnsMode.map { .string($0.rawValue) } ?? .null,
            "nameservers": overrides.nameservers.map { .array($0.map(AIJSONValue.string)) } ?? .null,
            "fallback": overrides.fallback.map { .array($0.map(AIJSONValue.string)) } ?? .null,
            "fakeIPFilter": overrides.fakeIPFilter.map { .array($0.map(AIJSONValue.string)) } ?? .null,
            "dnsRespectRules": overrides.dnsRespectRules.map(AIJSONValue.bool) ?? .null,
            "dnsIPv6": overrides.dnsIPv6.map(AIJSONValue.bool) ?? .null,
            "logLevel": overrides.logLevel.map(AIJSONValue.string) ?? .null,
            "sniffer": overrides.sniffer.map(AIJSONValue.bool) ?? .null,
            "ntp": overrides.ntp.map(AIJSONValue.bool) ?? .null,
            "prependRules": .array(overrides.prependRules.map(AIJSONValue.string)),
            "appendRules": .array(overrides.appendRules.map(AIJSONValue.string))
        ])
    }

    private func statusName(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: "invalid"
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .connected: "connected"
        case .reasserting: "reasserting"
        case .disconnecting: "disconnecting"
        @unknown default: "unknown"
        }
    }

    private func recordAudit(
        request: AIControlRequest,
        risk: AIToolRiskLevel,
        succeeded: Bool,
        message: String,
        startedAt: ContinuousClock.Instant,
        snapshotId: UUID?
    ) {
        let elapsed = ContinuousClock.now - startedAt
        let durationMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        auditLog.record(AIControlAuditEntry(
            id: UUID(),
            timestamp: .now,
            source: request.source,
            clientInfo: request.clientInfo,
            tool: request.tool,
            riskLevel: risk,
            argumentsSummary: AIRedactor.summarizeArguments(request.arguments),
            succeeded: succeeded,
            message: message,
            durationMs: max(0, durationMs),
            snapshotId: snapshotId
        ))
    }
}
