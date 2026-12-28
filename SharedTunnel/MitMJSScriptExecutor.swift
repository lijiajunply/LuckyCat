import Foundation
import JavaScriptCore

/// Wire-format request payload passed from Go's `mitm.Engine` into Swift's
/// `JavaScriptCore` sandbox.
nonisolated struct MitMScriptEvalRequest: Codable, Sendable {
    let phase: String // "http-request" | "http-response" | "generic"
    let scriptId: String
    let scriptName: String
    let moduleId: String
    let moduleName: String
    let scriptPath: String?
    let inlineScript: String?
    let argument: String
    let timeoutSeconds: Double
    let binaryBodyMode: Bool
    let requestId: String
    let method: String
    let url: String
    let requestHeaders: [String: String]
    let requestBodyBase64: String?
    let responseStatus: Int?
    let responseHeaders: [String: String]?
    let responseBodyBase64: String?
}

/// Wire-format response payload returned back to Go's `mitm.Engine`.
nonisolated struct MitMScriptEvalResponse: Codable, Equatable, Sendable {
    struct ShortCircuitResponse: Codable, Equatable, Sendable {
        let status: Int
        let headers: [String: String]?
        let bodyBase64: String?
    }

    var modified: Bool = false
    var error: String?
    var url: String?
    var headers: [String: String]?
    var status: Int?
    var bodyBase64: String?
    var response: ShortCircuitResponse?

    static let passthrough = MitMScriptEvalResponse(modified: false)
}

/// Per-module persistent KV store backed by private storage with a hard 256 KB
/// cap per module namespace.
nonisolated final class MitMPersistentStore: @unchecked Sendable {
    static let maxBytesPerModule = 256 * 1024

    private let lock = NSLock()
    private let baseDirectory: URL?
    private var memoryStore: [String: [String: String]] = [:]

    init(baseDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory
    }

    func read(moduleID: String, key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let dict = loadLocked(moduleID: moduleID)
        return dict[key]
    }

    @discardableResult
    func write(moduleID: String, key: String, value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var dict = loadLocked(moduleID: moduleID)
        dict[key] = value
        guard let encoded = try? JSONEncoder().encode(dict),
              encoded.count <= Self.maxBytesPerModule else {
            return false
        }
        memoryStore[moduleID] = dict
        if let url = fileURL(for: moduleID) {
            try? PlatformEnvironment.write(encoded, to: url)
        }
        return true
    }

    func removeAll(moduleID: String) {
        lock.lock()
        defer { lock.unlock() }
        memoryStore.removeValue(forKey: moduleID)
        if let url = fileURL(for: moduleID) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func loadLocked(moduleID: String) -> [String: String] {
        if let cached = memoryStore[moduleID] {
            return cached
        }
        if let url = fileURL(for: moduleID),
           let data = try? PlatformEnvironment.read(url, maximumBytes: Self.maxBytesPerModule),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            memoryStore[moduleID] = decoded
            return decoded
        }
        return [:]
    }

    private func fileURL(for moduleID: String) -> URL? {
        guard let baseDirectory else { return nil }
        let safe = moduleID.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return baseDirectory.appending(path: "kv-\(safe).json")
    }
}

/// Shared sandboxed JavaScriptCore executor used by BOTH the main app
/// (`JSScriptRuntime`) and the PacketTunnel / System Extension (`ClashEngine`).
///
/// Guarantees:
/// - Concurrency cap: at most 2 simultaneous `JSContext` executions.
/// - Hard timeout: default 3s (capped at 10s), interrupts tight `while`/`for`/`do` loops cleanly.
/// - Zero filesystem / shell access; `$persistentStore` isolated per module (256 KB max).
/// - `$httpClient` adds anti-loop header `X-LuckyClash-Subrequest: 1` and enforces <= 5s timeout.
/// - Fail-Open on any syntax error, exception, timeout, or missing `$done()`.
nonisolated final class MitMJSScriptExecutor: @unchecked Sendable {
    static let maxConcurrency = 2
    static let maxSubrequestTimeoutSeconds: TimeInterval = 5.0
    static let notificationMinIntervalSeconds: TimeInterval = 5.0
    static let antiLoopHeader = "X-LuckyClash-Subrequest"

    struct SubrequestResult: Sendable {
        let error: String?
        let status: Int
        let headers: [String: String]
        let body: String
    }

    typealias SubrequestHandler = @Sendable (
        _ method: String,
        _ url: String,
        _ headers: [String: String],
        _ body: Data?,
        _ timeout: TimeInterval
    ) -> SubrequestResult

    typealias LogSink = @Sendable (MitMScriptLogEvent) -> Void
    typealias NotificationSink = @Sendable (_ moduleID: String, _ title: String, _ subtitle: String, _ body: String) -> Void

    private let concurrencyCondition = NSCondition()
    private var activeExecutions = 0
    private let workerQueue = DispatchQueue(
        label: "com.luckyfish.LuckyClash.MitM.JSWorker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stateLock = NSLock()
    private var lastNotificationTime: [String: Date] = [:]

    let persistentStore: MitMPersistentStore
    var logSink: LogSink?
    var notificationSink: NotificationSink?
    var subrequestHandler: SubrequestHandler?

    init(
        persistentStore: MitMPersistentStore? = nil,
        logSink: LogSink? = nil,
        notificationSink: NotificationSink? = nil,
        subrequestHandler: SubrequestHandler? = nil
    ) {
        if let persistentStore {
            self.persistentStore = persistentStore
        } else {
            let dir = (try? PlatformEnvironment.sharedContainer())?.appending(path: "MitM/PersistentStore", directoryHint: .isDirectory)
            self.persistentStore = MitMPersistentStore(baseDirectory: dir)
        }
        self.logSink = logSink
        self.notificationSink = notificationSink
        self.subrequestHandler = subrequestHandler
    }

    /// Evaluates a JSON-encoded `MitMScriptEvalRequest` from Go and returns a
    /// JSON-encoded `MitMScriptEvalResponse`. Never throws; Fail-Open on errors.
    func evaluateJSON(_ payloadJSON: String) -> String {
        guard let data = payloadJSON.data(using: .utf8),
              let request = try? JSONDecoder().decode(MitMScriptEvalRequest.self, from: data) else {
            return "{}"
        }

        let source = resolveScriptSource(for: request)
        guard let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            emitLog(module: request.moduleName, script: request.scriptName, level: "error", message: "脚本源码为空或未缓存，已按 Fail-Open 放行。")
            return "{}"
        }

        let response = execute(source: source, request: request)
        guard let encoded = try? JSONEncoder().encode(response),
              let text = String(data: encoded, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// Directly executes JS `source` against `request` inside a fresh sandboxed `JSContext`.
    func execute(source: String, request: MitMScriptEvalRequest) -> MitMScriptEvalResponse {
        let timeoutSeconds = min(max(request.timeoutSeconds > 0 ? request.timeoutSeconds : 3.0, 0.1), 10.0)
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        // Respect max concurrency of 2 contexts without blocking beyond timeout.
        guard acquireConcurrencySlot(until: deadline) else {
            emitLog(
                module: request.moduleName,
                script: request.scriptName,
                level: "warning",
                message: "脚本并发槽位已满（上限 \(Self.maxConcurrency)），已 Fail-Open 放行。"
            )
            return MitMScriptEvalResponse(modified: false, error: "concurrency limit reached")
        }

        let resultBox = ResultBox()

        workerQueue.async { [self] in
            defer { self.releaseConcurrencySlot() }
            autoreleasepool {
                self.runInContext(
                    source: source,
                    request: request,
                    deadline: deadline,
                    resultBox: resultBox
                )
            }
        }

        if let result = resultBox.wait(until: deadline.addingTimeInterval(0.05)) {
            return result
        }

        let timedOutMsg = "脚本执行超过 \(String(format: "%.1f", timeoutSeconds)) 秒，已强制中断并 Fail-Open 放行。"
        emitLog(module: request.moduleName, script: request.scriptName, level: "error", message: timedOutMsg)
        return MitMScriptEvalResponse(modified: false, error: "timeout")
    }

    private func acquireConcurrencySlot(until deadline: Date) -> Bool {
        concurrencyCondition.lock()
        defer { concurrencyCondition.unlock() }
        while activeExecutions >= Self.maxConcurrency {
            if !concurrencyCondition.wait(until: deadline) {
                return false
            }
        }
        activeExecutions += 1
        return true
    }

    private func releaseConcurrencySlot() {
        concurrencyCondition.lock()
        activeExecutions = max(0, activeExecutions - 1)
        concurrencyCondition.signal()
        concurrencyCondition.unlock()
    }

    // MARK: - JSContext Execution

    private func runInContext(
        source: String,
        request: MitMScriptEvalRequest,
        deadline: Date,
        resultBox: ResultBox
    ) {
        guard let vm = JSVirtualMachine(), let context = JSContext(virtualMachine: vm) else {
            resultBox.finish(with: MitMScriptEvalResponse(modified: false, error: "failed to create JSContext"))
            return
        }

        var exceptionRecorded: String?
        context.exceptionHandler = { [weak self] _, exception in
            let message = exception?.toString() ?? "Unknown JS error"
            exceptionRecorded = message
            self?.emitLog(
                module: request.moduleName,
                script: request.scriptName,
                level: "error",
                message: "JS 异常：\(message)"
            )
        }

        // 1. Timeout check helper injected into loops so infinite loops unwind cleanly.
        let checkTimeout: @convention(block) () -> Void = {
            if Date() >= deadline {
                if let ctx = JSContext.current() {
                    ctx.exception = JSValue(newErrorFromMessage: "LuckyClash script execution timed out", in: ctx)
                }
            }
        }
        context.setObject(checkTimeout, forKeyedSubscript: "__lc_check_timeout" as NSString)

        // 2. $environment
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        #if os(macOS)
        let systemName = "macOS"
        #else
        let systemName = "iOS"
        #endif
        context.setObject(
            [
                "system": systemName,
                "app": "LuckyClash",
                "app-version": appVersion,
            ],
            forKeyedSubscript: "$environment" as NSString
        )

        // 3. $argument
        context.setObject(request.argument, forKeyedSubscript: "$argument" as NSString)

        // 4. $request
        var reqObj: [String: Any] = [
            "id": request.requestId,
            "method": request.method,
            "url": request.url,
            "headers": request.requestHeaders,
        ]
        if let reqB64 = request.requestBodyBase64, let rawData = Data(base64Encoded: reqB64) {
            if request.binaryBodyMode {
                reqObj["body"] = Self.makeUint8Array(from: rawData, in: context) ?? NSNull()
            } else {
                reqObj["body"] = String(data: rawData, encoding: .utf8) ?? ""
            }
        } else {
            reqObj["body"] = ""
        }
        context.setObject(reqObj, forKeyedSubscript: "$request" as NSString)

        // 5. $response (only in http-response phase)
        if request.phase == "http-response" {
            var respObj: [String: Any] = [
                "status": request.responseStatus ?? 200,
                "headers": request.responseHeaders ?? [:],
            ]
            if let respB64 = request.responseBodyBase64, let rawData = Data(base64Encoded: respB64) {
                if request.binaryBodyMode {
                    respObj["body"] = Self.makeUint8Array(from: rawData, in: context) ?? NSNull()
                } else {
                    respObj["body"] = String(data: rawData, encoding: .utf8) ?? ""
                }
            } else {
                respObj["body"] = ""
            }
            context.setObject(respObj, forKeyedSubscript: "$response" as NSString)
        }

        // 6. console.log / warn / error
        let logHandler: @convention(block) (String, String) -> Void = { [weak self] level, text in
            self?.emitLog(module: request.moduleName, script: request.scriptName, level: level, message: text)
        }
        context.setObject(logHandler, forKeyedSubscript: "__lc_console" as NSString)
        context.evaluateScript("""
        var console = {
            log: function() { __lc_console("info", Array.prototype.slice.call(arguments).map(function(a){ return typeof a === "object" ? JSON.stringify(a) : String(a); }).join(" ")); },
            warn: function() { __lc_console("warning", Array.prototype.slice.call(arguments).map(function(a){ return typeof a === "object" ? JSON.stringify(a) : String(a); }).join(" ")); },
            error: function() { __lc_console("error", Array.prototype.slice.call(arguments).map(function(a){ return typeof a === "object" ? JSON.stringify(a) : String(a); }).join(" ")); }
        };
        """)

        // 7. $persistentStore (isolated by moduleId, 256 KB limit)
        let moduleID = request.moduleId.isEmpty ? "default" : request.moduleId
        let storeRead: @convention(block) (String) -> Any = { [weak self] key in
            self?.persistentStore.read(moduleID: moduleID, key: key) ?? NSNull()
        }
        let storeWrite: @convention(block) (String, String) -> Bool = { [weak self] value, key in
            self?.persistentStore.write(moduleID: moduleID, key: key, value: value) ?? false
        }
        context.setObject(
            ["read": storeRead, "write": storeWrite],
            forKeyedSubscript: "$persistentStore" as NSString
        )

        // 8. $notification.post (rate-limited)
        let notifyPost: @convention(block) (String, String, String) -> Void = { [weak self] title, subtitle, body in
            self?.handleNotification(moduleID: moduleID, title: title, subtitle: subtitle, body: body)
        }
        context.setObject(["post": notifyPost], forKeyedSubscript: "$notification" as NSString)

        // 9. $httpClient.get / post / put / delete (anti-loop + <= 5s timeout)
        let httpInvoke: @convention(block) (String, JSValue, JSValue) -> Void = { [weak self] method, optionsVal, callbackVal in
            guard let self else { return }
            let remaining = max(0.2, min(Self.maxSubrequestTimeoutSeconds, deadline.timeIntervalSinceNow))
            let (urlStr, headers, bodyData) = Self.parseHTTPClientOptions(optionsVal)
            guard !urlStr.isEmpty else {
                callbackVal.call(withArguments: ["Invalid URL", NSNull(), NSNull()])
                return
            }
            let result = self.performSubrequest(
                method: method,
                url: urlStr,
                headers: headers,
                body: bodyData,
                timeout: remaining
            )
            if let err = result.error {
                callbackVal.call(withArguments: [err, NSNull(), NSNull()])
            } else {
                let respDict: [String: Any] = [
                    "status": result.status,
                    "headers": result.headers,
                ]
                callbackVal.call(withArguments: [NSNull(), respDict, result.body])
            }
        }
        context.setObject(httpInvoke, forKeyedSubscript: "__lc_http_invoke" as NSString)
        context.evaluateScript("""
        var $httpClient = {
            get: function(opts, cb) { __lc_http_invoke("GET", opts, cb); },
            post: function(opts, cb) { __lc_http_invoke("POST", opts, cb); },
            put: function(opts, cb) { __lc_http_invoke("PUT", opts, cb); },
            delete: function(opts, cb) { __lc_http_invoke("DELETE", opts, cb); }
        };
        """)

        // 10. $done(result)
        let doneBlock: @convention(block) (JSValue?) -> Void = { value in
            let parsed = Self.parseDoneValue(value, phase: request.phase)
            resultBox.finish(with: parsed)
        }
        context.setObject(doneBlock, forKeyedSubscript: "$done" as NSString)

        // Instrument loop headers with `__lc_check_timeout()` to safely interrupt infinite loops.
        let guardedSource = Self.instrumentLoopsForTimeout(source)
        _ = context.evaluateScript(guardedSource)

        // If script finished synchronously without calling `$done()`, Fail-Open immediately.
        if !resultBox.isFinished {
            if let exceptionRecorded {
                resultBox.finish(with: MitMScriptEvalResponse(modified: false, error: exceptionRecorded))
            } else {
                emitLog(
                    module: request.moduleName,
                    script: request.scriptName,
                    level: "warning",
                    message: "脚本未调用 $done()，已按 Fail-Open 放行。"
                )
                resultBox.finish(with: .passthrough)
            }
        }
    }

    // MARK: - Helpers

    private func resolveScriptSource(for request: MitMScriptEvalRequest) -> String? {
        if let inline = request.inlineScript, !inline.isEmpty {
            return inline
        }
        if let path = request.scriptPath, !path.isEmpty {
            if let cached = MitMTunnelStore.loadScriptBody(key: path) {
                return cached
            }
        }
        return nil
    }

    private func emitLog(module: String, script: String, level: String, message: String) {
        let redacted = Self.redactLogText(message)
        let event = MitMScriptLogEvent(
            moduleName: module,
            scriptName: script,
            level: level,
            message: redacted
        )
        logSink?(event)
    }

    private static func redactLogText(_ text: String) -> String {
        var output = text
        let patterns = [
            #"(?i)(password|passwd|pwd|token|secret|api[_-]?key|auth)\s*[:=]\s*[^\s,&;"']+"#,
            #"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+"#,
            #"(?i)Basic\s+[A-Za-z0-9+/=]+"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(output.startIndex..., in: output)
                output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "[REDACTED]")
            }
        }
        return output
    }

    private func handleNotification(moduleID: String, title: String, subtitle: String, body: String) {
        let now = Date()
        let allowed = stateLock.withLock { () -> Bool in
            if let last = lastNotificationTime[moduleID],
               now.timeIntervalSince(last) < Self.notificationMinIntervalSeconds {
                return false
            }
            lastNotificationTime[moduleID] = now
            return true
        }
        guard allowed else { return }
        notificationSink?(moduleID, title, subtitle, body)
    }

    private func performSubrequest(
        method: String,
        url urlString: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) -> SubrequestResult {
        var finalHeaders = headers
        // Anti-loop marker ensures Go MitM skips script evaluation for subrequests.
        finalHeaders[Self.antiLoopHeader] = "1"

        if let custom = subrequestHandler {
            return custom(method, urlString, finalHeaders, body, timeout)
        }

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return SubrequestResult(error: "Unsupported URL scheme", status: 0, headers: [:], body: "")
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in finalHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let cond = NSCondition()
        var done = false
        var captured = SubrequestResult(error: "Subrequest timed out", status: 0, headers: [:], body: "")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        let task = session.dataTask(with: req) { data, response, error in
            let outcome: SubrequestResult
            if let error {
                outcome = SubrequestResult(error: error.localizedDescription, status: 0, headers: [:], body: "")
            } else {
                let httpResp = response as? HTTPURLResponse
                var respHeaders: [String: String] = [:]
                if let all = httpResp?.allHeaderFields {
                    for (k, v) in all {
                        respHeaders[String(describing: k)] = String(describing: v)
                    }
                }
                let limitedData = data.map { Data($0.prefix(512 * 1024)) } ?? Data()
                let text = String(data: limitedData, encoding: .utf8) ?? ""
                outcome = SubrequestResult(
                    error: nil,
                    status: httpResp?.statusCode ?? 200,
                    headers: respHeaders,
                    body: text
                )
            }
            session.finishTasksAndInvalidate()
            cond.lock()
            captured = outcome
            done = true
            cond.broadcast()
            cond.unlock()
        }
        task.resume()
        let waitDeadline = Date().addingTimeInterval(timeout + 0.1)
        cond.lock()
        while !done {
            if !cond.wait(until: waitDeadline) {
                task.cancel()
                break
            }
        }
        let result = captured
        cond.unlock()
        return result
    }

    private static func parseHTTPClientOptions(_ value: JSValue) -> (String, [String: String], Data?) {
        if value.isString {
            return (value.toString() ?? "", [:], nil)
        }
        guard let dict = value.toDictionary() else {
            return ("", [:], nil)
        }
        let url = dict["url"] as? String ?? ""
        var headers: [String: String] = [:]
        if let rawHeaders = dict["headers"] as? [String: Any] {
            for (k, v) in rawHeaders {
                headers[k] = String(describing: v)
            }
        }
        var body: Data?
        if let bodyStr = dict["body"] as? String {
            body = Data(bodyStr.utf8)
        }
        return (url, headers, body)
    }

    private static func makeUint8Array(from data: Data, in context: JSContext) -> JSValue? {
        guard let ctor = context.objectForKeyedSubscript("Uint8Array"),
              let arr = ctor.construct(withArguments: [data.count]) else {
            return nil
        }
        for (i, byte) in data.enumerated() {
            arr.setValue(byte, at: i)
        }
        return arr
    }

    private static func extractBodyData(from jsVal: JSValue) -> Data? {
        if jsVal.isUndefined || jsVal.isNull {
            return nil
        }
        if jsVal.isString {
            return Data((jsVal.toString() ?? "").utf8)
        }
        // Check for Uint8Array / array-like byte buffer
        if let lengthVal = jsVal.forProperty("byteLength"), lengthVal.isNumber {
            let count = Int(lengthVal.toInt32())
            if count >= 0 && count <= 2 * 1024 * 1024 {
                var bytes = [UInt8](repeating: 0, count: count)
                for i in 0..<count {
                    bytes[i] = UInt8(truncatingIfNeeded: jsVal.atIndex(i).toInt32())
                }
                return Data(bytes)
            }
        }
        if let str = jsVal.toString() {
            return Data(str.utf8)
        }
        return nil
    }

    private static func parseDoneValue(_ value: JSValue?, phase: String) -> MitMScriptEvalResponse {
        guard let value, !value.isUndefined, !value.isNull, value.isObject else {
            return .passthrough
        }

        // Check short-circuit `{ response: { status, headers, body } }` for http-request.
        if phase == "http-request",
           let respVal = value.forProperty("response"),
           !respVal.isUndefined, !respVal.isNull, respVal.isObject {
            let statusVal = respVal.forProperty("status")
            let status = (statusVal?.isNumber == true) ? Int(statusVal!.toInt32()) : 200
            let headers = extractHeaders(respVal.forProperty("headers"))
            let bodyData = respVal.forProperty("body").flatMap(extractBodyData)
            return MitMScriptEvalResponse(
                modified: true,
                response: MitMScriptEvalResponse.ShortCircuitResponse(
                    status: status,
                    headers: headers,
                    bodyBase64: bodyData?.base64EncodedString()
                )
            )
        }

        var response = MitMScriptEvalResponse(modified: false)

        if let urlVal = value.forProperty("url"), urlVal.isString, let urlStr = urlVal.toString(), !urlStr.isEmpty {
            response.url = urlStr
            response.modified = true
        }
        if let statusVal = value.forProperty("status"), statusVal.isNumber {
            let code = Int(statusVal.toInt32())
            if (100...599).contains(code) {
                response.status = code
                response.modified = true
            }
        }
        if let headers = extractHeaders(value.forProperty("headers")) {
            response.headers = headers
            response.modified = true
        }
        if let bodyProp = value.forProperty("body"), !bodyProp.isUndefined, !bodyProp.isNull,
           let bodyData = extractBodyData(from: bodyProp) {
            response.bodyBase64 = bodyData.base64EncodedString()
            response.modified = true
        }

        return response
    }

    private static func extractHeaders(_ value: JSValue?) -> [String: String]? {
        guard let value, !value.isUndefined, !value.isNull, let dict = value.toDictionary() else {
            return nil
        }
        var out: [String: String] = [:]
        for (k, v) in dict {
            out[String(describing: k)] = String(describing: v)
        }
        return out
    }

    /// Inserts `__lc_check_timeout();` at the start of `while (...) {`,
    /// `for (...) {`, and `do {` loop bodies while ignoring string literals
    /// and comments so infinite loops throw and unwind cleanly on deadline.
    static func instrumentLoopsForTimeout(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n + 64)

        var i = 0
        var inSingle = false
        var inDouble = false
        var inTemplate = false
        var inLineComment = false
        var inBlockComment = false

        func isIdentChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "$"
        }

        func matchKeyword(_ kw: [Character], at idx: Int) -> Bool {
            if idx > 0 && isIdentChar(chars[idx - 1]) { return false }
            guard idx + kw.count <= n else { return false }
            for k in 0..<kw.count {
                if chars[idx + k] != kw[k] { return false }
            }
            if idx + kw.count < n && isIdentChar(chars[idx + kw.count]) { return false }
            return true
        }

        let kwWhile = Array("while")
        let kwFor = Array("for")
        let kwDo = Array("do")

        while i < n {
            let c = chars[i]
            if inLineComment {
                out.append(c)
                if c == "\n" { inLineComment = false }
                i += 1
                continue
            }
            if inBlockComment {
                out.append(c)
                if c == "*" && i + 1 < n && chars[i + 1] == "/" {
                    out.append("/")
                    inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if inSingle || inDouble || inTemplate {
                out.append(c)
                if c == "\\" && i + 1 < n {
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
                if inSingle && c == "'" { inSingle = false }
                else if inDouble && c == "\"" { inDouble = false }
                else if inTemplate && c == "`" { inTemplate = false }
                i += 1
                continue
            }

            if c == "/" && i + 1 < n {
                if chars[i + 1] == "/" {
                    inLineComment = true
                    out.append("//")
                    i += 2
                    continue
                } else if chars[i + 1] == "*" {
                    inBlockComment = true
                    out.append("/*")
                    i += 2
                    continue
                }
            }
            if c == "'" { inSingle = true; out.append(c); i += 1; continue }
            if c == "\"" { inDouble = true; out.append(c); i += 1; continue }
            if c == "`" { inTemplate = true; out.append(c); i += 1; continue }

            // Handle `while (...) {` and `for (...) {`
            if matchKeyword(kwWhile, at: i) || matchKeyword(kwFor, at: i) {
                let kwLen = matchKeyword(kwWhile, at: i) ? 5 : 3
                var j = i + kwLen
                while j < n && chars[j].isWhitespace { j += 1 }
                if j < n && chars[j] == "(" {
                    var depth = 0
                    var k = j
                    var sSingle = false, sDouble = false, sTpl = false
                    while k < n {
                        let ch = chars[k]
                        if sSingle || sDouble || sTpl {
                            if ch == "\\" && k + 1 < n { k += 2; continue }
                            if sSingle && ch == "'" { sSingle = false }
                            else if sDouble && ch == "\"" { sDouble = false }
                            else if sTpl && ch == "`" { sTpl = false }
                        } else {
                            if ch == "'" { sSingle = true }
                            else if ch == "\"" { sDouble = true }
                            else if ch == "`" { sTpl = true }
                            else if ch == "(" { depth += 1 }
                            else if ch == ")" {
                                depth -= 1
                                if depth == 0 { k += 1; break }
                            }
                        }
                        k += 1
                    }
                    var braceIdx = k
                    while braceIdx < n && chars[braceIdx].isWhitespace { braceIdx += 1 }
                    if braceIdx < n && chars[braceIdx] == "{" {
                        for p in i...braceIdx { out.append(chars[p]) }
                        out.append(" __lc_check_timeout(); ")
                        i = braceIdx + 1
                        continue
                    }
                }
            } else if matchKeyword(kwDo, at: i) {
                var braceIdx = i + 2
                while braceIdx < n && chars[braceIdx].isWhitespace { braceIdx += 1 }
                if braceIdx < n && chars[braceIdx] == "{" {
                    for p in i...braceIdx { out.append(chars[p]) }
                    out.append(" __lc_check_timeout(); ")
                    i = braceIdx + 1
                    continue
                }
            }

            out.append(c)
            i += 1
        }
        return out
    }

    private final class ResultBox: @unchecked Sendable {
        private let condition = NSCondition()
        private var finished = false
        private var value: MitMScriptEvalResponse = .passthrough

        var isFinished: Bool {
            condition.lock()
            defer { condition.unlock() }
            return finished
        }

        func finish(with response: MitMScriptEvalResponse) {
            condition.lock()
            if !finished {
                finished = true
                value = response
                condition.broadcast()
            }
            condition.unlock()
        }

        func wait(until deadline: Date) -> MitMScriptEvalResponse? {
            condition.lock()
            defer { condition.unlock() }
            while !finished {
                if !condition.wait(until: deadline) {
                    return nil
                }
            }
            return value
        }
    }
}
