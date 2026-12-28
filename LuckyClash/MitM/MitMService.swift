import Foundation
import Observation

/// Central app-level coordinator for MitM configuration, Root CA trust state,
/// `.lcmodule` / `.sgmodule` modules, custom rules/scripts, pinning circuit
/// breaker state, and in-memory HTTP transaction capture.
@Observable
@MainActor
final class MitMService {
    enum Failure: LocalizedError {
        case invalidModuleURL
        case downloadFailed(Int)
        case invalidModuleContent

        var errorDescription: String? {
            switch self {
            case .invalidModuleURL: "仅支持通过 HTTPS/HTTP 链接导入模块。"
            case .downloadFailed(let status): "下载模块失败（HTTP \(status)）。"
            case .invalidModuleContent: "模块内容为空、超出 2 MB 上限或无法解析为 UTF-8 文本。"
            }
        }
    }

    static let maxCapturedTransactions = 100
    static let maxScriptLogs = 300

    struct PersistedState: Codable, Equatable {
        var configuration: MitMConfiguration = MitMConfiguration()
        var modules: [RewriteModule] = []
        var customURLRewrites: [ParsedRewriteRule.URLRewrite] = []
        var customHeaderRewrites: [ParsedRewriteRule.HeaderRewrite] = []
        var customMapLocals: [ParsedRewriteRule.MapLocal] = []
        var customScripts: [ParsedScriptRule] = []
    }

    private(set) var configuration: MitMConfiguration = MitMConfiguration()
    private(set) var modules: [RewriteModule] = []
    private(set) var customURLRewrites: [ParsedRewriteRule.URLRewrite] = []
    private(set) var customHeaderRewrites: [ParsedRewriteRule.HeaderRewrite] = []
    private(set) var customMapLocals: [ParsedRewriteRule.MapLocal] = []
    private(set) var customScripts: [ParsedScriptRule] = []

    private(set) var caMetadata: MitMRootCAMetadata?
    private(set) var caTrustStatus: MitMCATrustStatus = .notGenerated
    private(set) var transactions: [HTTPTransactionRecord] = []
    private(set) var scriptLogs: [MitMScriptLogEvent] = []
    private(set) var lastErrorMessage: String?

    @ObservationIgnored let certificateStore: MitMCertificateStore
    @ObservationIgnored let profileServer = LocalProfileServer()
    @ObservationIgnored let pinningGuard: PinningGuard
    @ObservationIgnored let scriptRuntime: JSScriptRuntime
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored var onConfigurationChanged: (@MainActor (_ rulesChanged: Bool) async -> Void)?

    init(
        certificateStore: MitMCertificateStore = .shared,
        stateURL: URL? = nil,
        scriptRuntime: JSScriptRuntime? = nil
    ) {
        self.certificateStore = certificateStore
        self.stateURL = stateURL ?? PlatformEnvironment.applicationSupportDirectory.appending(path: "mitm-state.json")
        self.pinningGuard = PinningGuard()
        self.scriptRuntime = scriptRuntime ?? JSScriptRuntime()
        loadPersistedState()
        refreshCAStatus()
        publishCompiledSnapshot()
    }

    // MARK: - Root CA Management

    func refreshCAStatus() {
        caMetadata = certificateStore.loadMetadata()
        caTrustStatus = certificateStore.evaluateSystemTrust()
    }

    @discardableResult
    func generateRootCA() throws -> MitMRootCAMetadata {
        let generated = try certificateStore.generateRootCA()
        caMetadata = generated.metadata
        caTrustStatus = certificateStore.evaluateSystemTrust()
        publishCompiledSnapshot()
        return generated.metadata
    }

    func deleteRootCA() {
        certificateStore.deleteRootCA()
        caMetadata = nil
        caTrustStatus = .notGenerated
        if configuration.enabled {
            configuration.enabled = false
            saveAndPublish(rulesChanged: false)
        } else {
            publishCompiledSnapshot()
        }
    }

    func startLocalProfileDownloadServer() async throws -> URL {
        let profileData = try certificateStore.exportMobileConfig()
        let cerData = try? certificateStore.exportCER()
        return try await profileServer.start(mobileConfig: profileData, cerData: cerData, lifetimeSeconds: 60)
    }

    func stopLocalProfileDownloadServer() {
        profileServer.stop()
    }

    // MARK: - MitM Configuration Mutations

    func setEnabled(_ enabled: Bool) {
        if enabled && !certificateStore.hasRootCA {
            lastErrorMessage = "请先生成并信任本地 Root CA 证书后再开启 MitM。"
            return
        }
        configuration.enabled = enabled
        lastErrorMessage = nil
        saveAndPublish(rulesChanged: false)
    }

    func setCaptureTraffic(_ enabled: Bool) {
        configuration.captureTraffic = enabled
        saveAndPublish(rulesChanged: false)
    }

    func setAutoBypassPinning(_ enabled: Bool) {
        configuration.autoBypassPinning = enabled
        saveAndPublish(rulesChanged: false)
    }

    func setSkipServerCertVerify(_ enabled: Bool) {
        configuration.skipServerCertVerify = enabled
        saveAndPublish(rulesChanged: false)
    }

    /// Adds a hostname or `-exclusion` pattern after strict wildcard validation.
    @discardableResult
    func addHostname(_ raw: String) -> String? {
        switch PinningGuard.validateHostnamePattern(raw) {
        case .valid(let normalized, _):
            if !configuration.hostnames.contains(normalized) {
                configuration.hostnames.append(normalized)
                saveAndPublish(rulesChanged: false)
            }
            return nil
        case .rejected(let reason):
            return reason
        }
    }

    func removeHostname(_ hostname: String) {
        configuration.hostnames.removeAll { $0 == hostname }
        saveAndPublish(rulesChanged: false)
    }

    func removePinningBypass(host: String) {
        pinningGuard.removeBypass(host: host)
        configuration.pinningBypassedHosts = pinningGuard.allBypassedHosts()
        saveAndPublish(rulesChanged: false)
    }

    func recordPinningEvents(_ events: [MitMPinningEvent]) {
        guard !events.isEmpty else { return }
        var changed = false
        for event in events {
            if pinningGuard.recordTLSFailure(
                host: event.host,
                reason: event.reason,
                autoBypassEnabled: configuration.autoBypassPinning,
                at: event.timestamp
            ) {
                changed = true
            }
        }
        if changed {
            configuration.pinningBypassedHosts = pinningGuard.allBypassedHosts()
            saveAndPublish(rulesChanged: false)
        }
    }

    // MARK: - Module Management

    @discardableResult
    func importModule(rawContent: String, sourceURL: URL? = nil, enabled: Bool = true) -> (RewriteModule, ParsedModuleDocument) {
        let parsed = ModuleParser.parse(rawContent)
        let module = RewriteModule(
            name: parsed.name,
            description: parsed.description,
            version: parsed.version,
            author: parsed.author,
            sourceURL: sourceURL,
            enabled: enabled,
            arguments: parsed.defaultArguments,
            argumentDescriptions: parsed.argumentDescriptions,
            rawContent: rawContent,
            updatedAt: Date(),
            parsedSummary: parsed.summary
        )
        modules.append(module)
        saveAndPublish(rulesChanged: enabled && !parsed.rules.isEmpty)
        Task { await prefetchRemoteScripts(for: parsed) }
        return (module, parsed)
    }

    func importModule(from url: URL) async throws -> (RewriteModule, ParsedModuleDocument) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw Failure.invalidModuleURL
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw Failure.downloadFailed(http.statusCode)
        }
        guard data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.invalidModuleContent
        }
        return importModule(rawContent: text, sourceURL: url, enabled: true)
    }

    func setModuleEnabled(_ id: UUID, enabled: Bool) {
        guard let idx = modules.firstIndex(where: { $0.id == id }) else { return }
        guard modules[idx].enabled != enabled else { return }
        modules[idx].enabled = enabled
        let hasRules = modules[idx].parsedSummary.ruleCount > 0
        saveAndPublish(rulesChanged: hasRules)
    }

    func updateModuleArguments(_ id: UUID, arguments: [String: String]) {
        guard let idx = modules.firstIndex(where: { $0.id == id }) else { return }
        modules[idx].arguments = arguments
        let parsed = ModuleParser.parse(modules[idx].rawContent, argumentOverrides: arguments)
        modules[idx].parsedSummary = parsed.summary
        modules[idx].updatedAt = Date()
        saveAndPublish(rulesChanged: modules[idx].enabled && !parsed.rules.isEmpty)
    }

    func refreshModule(_ id: UUID) async throws {
        guard let idx = modules.firstIndex(where: { $0.id == id }),
              let sourceURL = modules[idx].sourceURL else {
            return
        }
        let (data, response) = try await URLSession.shared.data(from: sourceURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw Failure.downloadFailed(http.statusCode)
        }
        guard data.count <= 2 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw Failure.invalidModuleContent
        }
        let existingArgs = modules[idx].arguments
        let parsed = ModuleParser.parse(text, argumentOverrides: existingArgs)
        var mergedArgs = parsed.defaultArguments
        for (k, v) in existingArgs where mergedArgs[k] != nil {
            mergedArgs[k] = v
        }
        modules[idx].name = parsed.name
        modules[idx].description = parsed.description
        modules[idx].version = parsed.version
        modules[idx].author = parsed.author
        modules[idx].arguments = mergedArgs
        modules[idx].argumentDescriptions = parsed.argumentDescriptions
        modules[idx].rawContent = text
        modules[idx].parsedSummary = parsed.summary
        modules[idx].updatedAt = Date()
        saveAndPublish(rulesChanged: modules[idx].enabled)
        await prefetchRemoteScripts(for: parsed)
    }

    func removeModule(_ id: UUID) {
        guard let idx = modules.firstIndex(where: { $0.id == id }) else { return }
        let hadRules = modules[idx].enabled && modules[idx].parsedSummary.ruleCount > 0
        modules.remove(at: idx)
        scriptRuntime.persistentStore.removeAll(moduleID: id.uuidString)
        saveAndPublish(rulesChanged: hadRules)
    }

    // MARK: - Custom Rules & Scripts

    func addCustomURLRewrite(_ rule: ParsedRewriteRule.URLRewrite) {
        customURLRewrites.append(rule)
        saveAndPublish(rulesChanged: false)
    }

    func removeCustomURLRewrite(_ id: UUID) {
        customURLRewrites.removeAll { $0.id == id }
        saveAndPublish(rulesChanged: false)
    }

    func addCustomHeaderRewrite(_ rule: ParsedRewriteRule.HeaderRewrite) {
        customHeaderRewrites.append(rule)
        saveAndPublish(rulesChanged: false)
    }

    func removeCustomHeaderRewrite(_ id: UUID) {
        customHeaderRewrites.removeAll { $0.id == id }
        saveAndPublish(rulesChanged: false)
    }

    func addCustomMapLocal(_ rule: ParsedRewriteRule.MapLocal) {
        customMapLocals.append(rule)
        saveAndPublish(rulesChanged: false)
    }

    func removeCustomMapLocal(_ id: UUID) {
        customMapLocals.removeAll { $0.id == id }
        saveAndPublish(rulesChanged: false)
    }

    func saveCustomScript(_ script: ParsedScriptRule) {
        if let idx = customScripts.firstIndex(where: { $0.id == script.id }) {
            customScripts[idx] = script
        } else {
            customScripts.append(script)
        }
        saveAndPublish(rulesChanged: false)
    }

    func removeCustomScript(_ id: UUID) {
        customScripts.removeAll { $0.id == id }
        saveAndPublish(rulesChanged: false)
    }

    // MARK: - Transactions & Script Logs (In-Memory Ring Buffers)

    func appendTransactions(_ incoming: [HTTPTransactionRecord]) {
        guard !incoming.isEmpty else { return }
        for item in incoming {
            transactions.removeAll { $0.id == item.id }
            transactions.insert(item, at: 0)
        }
        if transactions.count > Self.maxCapturedTransactions {
            transactions.removeLast(transactions.count - Self.maxCapturedTransactions)
        }
    }

    func clearTransactions() {
        transactions.removeAll()
    }

    func appendScriptLogs(_ incoming: [MitMScriptLogEvent]) {
        guard !incoming.isEmpty else { return }
        for entry in incoming {
            let safe = MitMScriptLogEvent(
                id: entry.id,
                timestamp: entry.timestamp,
                moduleName: entry.moduleName,
                scriptName: entry.scriptName,
                level: entry.level,
                message: AIRedactor.redactLogPayload(entry.message, strict: false)
            )
            scriptLogs.insert(safe, at: 0)
        }
        if scriptLogs.count > Self.maxScriptLogs {
            scriptLogs.removeLast(scriptLogs.count - Self.maxScriptLogs)
        }
    }

    func clearScriptLogs() {
        scriptLogs.removeAll()
        scriptRuntime.clearLogs()
    }

    // MARK: - Effective Rules & Compiled Snapshot

    /// All `[Rule]` lines contributed by enabled modules, merged into
    /// `ClashOverridePipeline` automatically.
    var enabledModuleRules: [String] {
        var rules: [String] = []
        var seen: Set<String> = []
        for module in modules where module.enabled {
            let parsed = ModuleParser.parse(module.rawContent, argumentOverrides: module.arguments)
            for rule in parsed.rules where !seen.contains(rule) {
                seen.insert(rule)
                rules.append(rule)
            }
        }
        return rules
    }

    /// Effective MitM whitelist combining user config + enabled modules, with
    /// built-in protected domains & pinning bypassed hosts explicitly excluded.
    var effectiveHostnames: [String] {
        compileSnapshot().hostnames
    }

    func compileSnapshot() -> MitMCompiledSnapshot {
        var hostnames = configuration.hostnames
        var urlRewrites: [MitMCompiledSnapshot.URLRewriteRule] = customURLRewrites.map {
            .init(id: $0.id.uuidString, pattern: $0.pattern, replacement: $0.replacement, action: $0.action.rawValue, moduleName: "自定义")
        }
        var headerRewrites: [MitMCompiledSnapshot.HeaderRewriteRule] = customHeaderRewrites.map {
            .init(
                id: $0.id.uuidString,
                scope: $0.scope.rawValue,
                pattern: $0.pattern,
                action: $0.action.rawValue,
                headerName: $0.headerName,
                matchValue: $0.matchValue,
                replacementValue: $0.replacementValue,
                moduleName: "自定义"
            )
        }
        var mapLocals: [MitMCompiledSnapshot.MapLocalRule] = customMapLocals.map {
            .init(
                id: $0.id.uuidString,
                pattern: $0.pattern,
                dataType: $0.dataType,
                data: $0.data,
                statusCode: $0.statusCode,
                headers: $0.headers,
                moduleName: "自定义"
            )
        }
        var scripts: [MitMCompiledSnapshot.ScriptRule] = customScripts.map {
            .init(
                id: $0.id.uuidString,
                name: $0.name,
                type: $0.type.rawValue,
                pattern: $0.pattern,
                requiresBody: $0.requiresBody,
                binaryBodyMode: $0.binaryBodyMode,
                maxSize: $0.maxSize,
                timeoutSeconds: $0.timeout,
                scriptPath: $0.scriptPath,
                inlineScript: $0.inlineScript,
                argument: $0.argument,
                moduleID: "custom",
                moduleName: "自定义脚本"
            )
        }

        for module in modules where module.enabled {
            let parsed = ModuleParser.parse(module.rawContent, argumentOverrides: module.arguments)
            switch parsed.mitm.mode {
            case .append:
                for h in parsed.mitm.hostnames where !hostnames.contains(h) {
                    hostnames.append(h)
                }
            case .insert:
                for h in parsed.mitm.hostnames.reversed() where !hostnames.contains(h) {
                    hostnames.insert(h, at: 0)
                }
            case .replace:
                for h in parsed.mitm.hostnames where !hostnames.contains(h) {
                    hostnames.append(h)
                }
            }

            for r in parsed.urlRewrites {
                urlRewrites.append(.init(id: r.id.uuidString, pattern: r.pattern, replacement: r.replacement, action: r.action.rawValue, moduleName: module.name))
            }
            for r in parsed.headerRewrites {
                headerRewrites.append(.init(id: r.id.uuidString, scope: r.scope.rawValue, pattern: r.pattern, action: r.action.rawValue, headerName: r.headerName, matchValue: r.matchValue, replacementValue: r.replacementValue, moduleName: module.name))
            }
            for r in parsed.mapLocals {
                mapLocals.append(.init(id: r.id.uuidString, pattern: r.pattern, dataType: r.dataType, data: r.data, statusCode: r.statusCode, headers: r.headers, moduleName: module.name))
            }
            for s in parsed.scripts {
                scripts.append(.init(id: s.id.uuidString, name: s.name, type: s.type.rawValue, pattern: s.pattern, requiresBody: s.requiresBody, binaryBodyMode: s.binaryBodyMode, maxSize: s.maxSize, timeoutSeconds: s.timeout, scriptPath: s.scriptPath, inlineScript: s.inlineScript, argument: s.argument, moduleID: module.id.uuidString, moduleName: module.name))
            }
        }

        // Always enforce built-in high-risk protection & automatic pinning circuit breaker.
        let excluded = Array(Set(PinningGuard.builtInProtectedPatterns + configuration.pinningBypassedHosts)).sorted()

        return MitMCompiledSnapshot(
            enabled: configuration.enabled,
            captureTraffic: configuration.captureTraffic,
            hostnames: hostnames,
            excludedHostnames: excluded,
            skipServerCertVerify: configuration.skipServerCertVerify,
            urlRewrites: urlRewrites,
            headerRewrites: headerRewrites,
            mapLocals: mapLocals,
            scripts: scripts,
            updatedAt: Date()
        )
    }

    // MARK: - Persistence & Hot Reload

    private func loadPersistedState() {
        guard let data = try? PlatformEnvironment.read(stateURL, maximumBytes: 4 * 1024 * 1024) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(PersistedState.self, from: data) else {
            return
        }
        configuration = state.configuration
        modules = state.modules
        customURLRewrites = state.customURLRewrites
        customHeaderRewrites = state.customHeaderRewrites
        customMapLocals = state.customMapLocals
        customScripts = state.customScripts
        pinningGuard.syncBypassedHosts(configuration.pinningBypassedHosts)
    }

    private func saveAndPublish(rulesChanged: Bool) {
        let state = PersistedState(
            configuration: configuration,
            modules: modules,
            customURLRewrites: customURLRewrites,
            customHeaderRewrites: customHeaderRewrites,
            customMapLocals: customMapLocals,
            customScripts: customScripts
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            try? PlatformEnvironment.write(data, to: stateURL)
        }
        publishCompiledSnapshot()
        if let callback = onConfigurationChanged {
            Task { await callback(rulesChanged) }
        }
    }

    private func publishCompiledSnapshot() {
        let snapshot = compileSnapshot()
        try? MitMTunnelStore.saveSnapshot(snapshot)
    }

    private func prefetchRemoteScripts(for parsed: ParsedModuleDocument) async {
        for script in parsed.scripts {
            guard let path = script.scriptPath,
                  let url = URL(string: path),
                  url.scheme?.lowercased() == "https" else { continue }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  data.count <= MitMTunnelStore.maximumScriptBytes,
                  let body = String(data: data, encoding: .utf8) else {
                continue
            }
            try? MitMTunnelStore.saveScriptBody(body, key: path)
        }
    }
}
