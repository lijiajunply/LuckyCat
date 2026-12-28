import Foundation

/// App-facing JavaScriptCore sandbox runtime supporting Surge-compatible
/// `$request`, `$response`, `$argument`, `$environment`, `$done`, `console.log`,
/// `$persistentStore`, `$httpClient`, and `$notification` APIs.
///
/// Shares the exact execution engine (`MitMJSScriptExecutor`) used inside the
/// PacketTunnel / System Extension so dry-run testing in the UI and live tunnel
/// execution behave identically.
nonisolated final class JSScriptRuntime: @unchecked Sendable {
    struct RequestContext: Sendable {
        var id: String = UUID().uuidString
        var method: String = "GET"
        var url: String
        var headers: [String: String] = [:]
        var body: Data? = nil
    }

    struct ResponseContext: Sendable {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data? = nil
    }

    struct ExecutionResult: Equatable, Sendable {
        var modified: Bool
        var error: String?
        var url: String?
        var headers: [String: String]?
        var status: Int?
        var body: Data?
        var shortCircuitResponse: ShortCircuit?
        var logs: [MitMScriptLogEvent]

        struct ShortCircuit: Equatable, Sendable {
            let status: Int
            let headers: [String: String]
            let body: Data
        }
    }

    private let executor: MitMJSScriptExecutor
    private let logLock = NSLock()
    private var logRing: [MitMScriptLogEvent] = []
    private let maxRingLogs: Int

    init(
        persistentStore: MitMPersistentStore? = nil,
        maxRingLogs: Int = 300,
        subrequestHandler: MitMJSScriptExecutor.SubrequestHandler? = nil,
        notificationSink: MitMJSScriptExecutor.NotificationSink? = nil
    ) {
        self.maxRingLogs = max(20, maxRingLogs)
        self.executor = MitMJSScriptExecutor(
            persistentStore: persistentStore,
            subrequestHandler: subrequestHandler
        )
        self.executor.notificationSink = notificationSink
        self.executor.logSink = { [weak self] event in
            self?.appendLog(event)
        }
    }

    var persistentStore: MitMPersistentStore {
        executor.persistentStore
    }

    var recentLogs: [MitMScriptLogEvent] {
        logLock.withLock { logRing }
    }

    func clearLogs() {
        logLock.withLock { logRing.removeAll() }
    }

    func evaluateRequestScript(
        source: String,
        scriptName: String = "script",
        moduleID: String = "default",
        moduleName: String = "自定义脚本",
        argument: String = "",
        timeoutSeconds: Double = ParsedScriptRule.defaultTimeoutSeconds,
        binaryBodyMode: Bool = false,
        request: RequestContext
    ) -> ExecutionResult {
        evaluate(
            phase: "http-request",
            source: source,
            scriptName: scriptName,
            moduleID: moduleID,
            moduleName: moduleName,
            argument: argument,
            timeoutSeconds: timeoutSeconds,
            binaryBodyMode: binaryBodyMode,
            request: request,
            response: nil
        )
    }

    func evaluateResponseScript(
        source: String,
        scriptName: String = "script",
        moduleID: String = "default",
        moduleName: String = "自定义脚本",
        argument: String = "",
        timeoutSeconds: Double = ParsedScriptRule.defaultTimeoutSeconds,
        binaryBodyMode: Bool = false,
        request: RequestContext,
        response: ResponseContext
    ) -> ExecutionResult {
        evaluate(
            phase: "http-response",
            source: source,
            scriptName: scriptName,
            moduleID: moduleID,
            moduleName: moduleName,
            argument: argument,
            timeoutSeconds: timeoutSeconds,
            binaryBodyMode: binaryBodyMode,
            request: request,
            response: response
        )
    }

    func evaluateGenericScript(
        source: String,
        scriptName: String = "generic",
        moduleID: String = "default",
        moduleName: String = "手动脚本",
        argument: String = "",
        timeoutSeconds: Double = ParsedScriptRule.defaultTimeoutSeconds
    ) -> ExecutionResult {
        evaluate(
            phase: "generic",
            source: source,
            scriptName: scriptName,
            moduleID: moduleID,
            moduleName: moduleName,
            argument: argument,
            timeoutSeconds: timeoutSeconds,
            binaryBodyMode: false,
            request: RequestContext(url: "https://luckyclash.local/generic"),
            response: nil
        )
    }

    private func evaluate(
        phase: String,
        source: String,
        scriptName: String,
        moduleID: String,
        moduleName: String,
        argument: String,
        timeoutSeconds: Double,
        binaryBodyMode: Bool,
        request: RequestContext,
        response: ResponseContext?
    ) -> ExecutionResult {
        let startLogCount = logLock.withLock { logRing.count }

        let evalRequest = MitMScriptEvalRequest(
            phase: phase,
            scriptId: UUID().uuidString,
            scriptName: scriptName,
            moduleId: moduleID,
            moduleName: moduleName,
            scriptPath: nil,
            inlineScript: source,
            argument: argument,
            timeoutSeconds: timeoutSeconds,
            binaryBodyMode: binaryBodyMode,
            requestId: request.id,
            method: request.method,
            url: request.url,
            requestHeaders: request.headers,
            requestBodyBase64: request.body?.base64EncodedString(),
            responseStatus: response?.status,
            responseHeaders: response?.headers,
            responseBodyBase64: response?.body?.base64EncodedString()
        )

        let raw = executor.execute(source: source, request: evalRequest)
        let capturedLogs = logLock.withLock { () -> [MitMScriptLogEvent] in
            if startLogCount < logRing.count {
                return Array(logRing[startLogCount...])
            }
            return []
        }

        let shortCircuit: ExecutionResult.ShortCircuit? = raw.response.map { sc in
            ExecutionResult.ShortCircuit(
                status: sc.status,
                headers: sc.headers ?? [:],
                body: sc.bodyBase64.flatMap { Data(base64Encoded: $0) } ?? Data()
            )
        }
        let bodyData = raw.bodyBase64.flatMap { Data(base64Encoded: $0) }

        return ExecutionResult(
            modified: raw.modified,
            error: raw.error,
            url: raw.url,
            headers: raw.headers,
            status: raw.status,
            body: bodyData,
            shortCircuitResponse: shortCircuit,
            logs: capturedLogs
        )
    }

    private func appendLog(_ event: MitMScriptLogEvent) {
        let sanitized = MitMScriptLogEvent(
            id: event.id,
            timestamp: event.timestamp,
            moduleName: event.moduleName,
            scriptName: event.scriptName,
            level: event.level,
            message: AIRedactor.redactLogPayload(event.message, strict: false)
        )
        logLock.withLock {
            logRing.append(sanitized)
            if logRing.count > maxRingLogs {
                logRing.removeFirst(logRing.count - maxRingLogs)
            }
        }
    }
}
