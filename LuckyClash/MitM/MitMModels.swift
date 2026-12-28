import Foundation

/// Global MitM engine configuration persisted locally on the device.
/// Note: MitM defaults to disabled and NEVER accepts bare `*` wildcards.
nonisolated struct MitMConfiguration: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var captureTraffic: Bool = false
    var hostnames: [String] = []            // 允许与排除列表（如 "-appleid.apple.com"）
    var autoBypassPinning: Bool = true
    var pinningBypassedHosts: [String] = [] // 自动熔断记录
    var skipServerCertVerify: Bool = false
}

/// Summary statistics extracted from a parsed `.lcmodule` / `.sgmodule` document.
nonisolated struct ParsedSummary: Codable, Equatable, Sendable {
    var ruleCount: Int = 0
    var urlRewriteCount: Int = 0
    var headerRewriteCount: Int = 0
    var mapLocalCount: Int = 0
    var scriptCount: Int = 0
    var mitmHostCount: Int = 0
    var warningCount: Int = 0
}

/// A user-installed `.lcmodule` or `.sgmodule`-compatible rewrite/script module.
nonisolated struct RewriteModule: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var description: String
    var version: String?
    var author: String?
    var sourceURL: URL?
    var enabled: Bool
    var arguments: [String: String]
    var argumentDescriptions: [String: String]
    var rawContent: String
    var updatedAt: Date
    var parsedSummary: ParsedSummary

    init(
        id: UUID = UUID(),
        name: String,
        description: String = "",
        version: String? = nil,
        author: String? = nil,
        sourceURL: URL? = nil,
        enabled: Bool = true,
        arguments: [String: String] = [:],
        argumentDescriptions: [String: String] = [:],
        rawContent: String,
        updatedAt: Date = Date(),
        parsedSummary: ParsedSummary = ParsedSummary()
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.version = version
        self.author = author
        self.sourceURL = sourceURL
        self.enabled = enabled
        self.arguments = arguments
        self.argumentDescriptions = argumentDescriptions
        self.rawContent = rawContent
        self.updatedAt = updatedAt
        self.parsedSummary = parsedSummary
    }
}

/// Native URL Rewrite, Header Rewrite, or Map Local rule parsed from a module
/// or authored directly by the user.
nonisolated enum ParsedRewriteRule: Identifiable, Codable, Equatable, Sendable {
    case url(URLRewrite)
    case header(HeaderRewrite)
    case mapLocal(MapLocal)

    var id: UUID {
        switch self {
        case .url(let r): r.id
        case .header(let r): r.id
        case .mapLocal(let r): r.id
        }
    }

    enum URLAction: String, Codable, CaseIterable, Sendable {
        case redirect302 = "302"
        case redirect307 = "307"
        case reject = "reject"
        case reject200 = "reject-200"
        case rejectImg = "reject-img"
        case rejectDict = "reject-dict"
        case rejectArray = "reject-array"
        case header = "header"
    }

    struct URLRewrite: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        var pattern: String
        var replacement: String
        var action: URLAction

        init(id: UUID = UUID(), pattern: String, replacement: String, action: URLAction) {
            self.id = id
            self.pattern = pattern
            self.replacement = replacement
            self.action = action
        }
    }

    enum HeaderScope: String, Codable, CaseIterable, Sendable {
        case httpRequest = "http-request"
        case httpResponse = "http-response"
    }

    enum HeaderAction: String, Codable, CaseIterable, Sendable {
        case add = "header-add"
        case replace = "header-replace"
        case replaceRegex = "header-replace-regex"
        case delete = "header-del"
    }

    struct HeaderRewrite: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        var scope: HeaderScope
        var pattern: String
        var action: HeaderAction
        var headerName: String
        var matchValue: String?
        var replacementValue: String?

        init(
            id: UUID = UUID(),
            scope: HeaderScope,
            pattern: String,
            action: HeaderAction,
            headerName: String,
            matchValue: String? = nil,
            replacementValue: String? = nil
        ) {
            self.id = id
            self.scope = scope
            self.pattern = pattern
            self.action = action
            self.headerName = headerName
            self.matchValue = matchValue
            self.replacementValue = replacementValue
        }
    }

    struct MapLocal: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        var pattern: String
        var dataType: String // "text" | "base64"
        var data: String
        var statusCode: Int
        var headers: [String: String]

        init(
            id: UUID = UUID(),
            pattern: String,
            dataType: String = "text",
            data: String,
            statusCode: Int = 200,
            headers: [String: String] = [:]
        ) {
            self.id = id
            self.pattern = pattern
            self.dataType = dataType
            self.data = data
            self.statusCode = statusCode
            self.headers = headers
        }
    }
}

/// Script definition parsed from `[Script]` section of a module or user editor.
nonisolated struct ParsedScriptRule: Identifiable, Codable, Equatable, Sendable {
    static let defaultMaxSize = 524_288        // 512 KB
    static let hardMaxSize = 2_097_152         // 2 MB
    static let defaultTimeoutSeconds: Double = 3.0
    static let hardMaxTimeoutSeconds: Double = 10.0

    enum ScriptType: String, Codable, CaseIterable, Sendable {
        case httpRequest = "http-request"
        case httpResponse = "http-response"
        case generic = "generic"
    }

    let id: UUID
    var name: String
    var type: ScriptType
    var pattern: String
    var requiresBody: Bool
    var binaryBodyMode: Bool
    var maxSize: Int
    var timeout: Double
    var scriptPath: String?
    var inlineScript: String?
    var argument: String

    init(
        id: UUID = UUID(),
        name: String,
        type: ScriptType,
        pattern: String = "",
        requiresBody: Bool = false,
        binaryBodyMode: Bool = false,
        maxSize: Int = ParsedScriptRule.defaultMaxSize,
        timeout: Double = ParsedScriptRule.defaultTimeoutSeconds,
        scriptPath: String? = nil,
        inlineScript: String? = nil,
        argument: String = ""
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.pattern = pattern
        self.requiresBody = requiresBody
        self.binaryBodyMode = binaryBodyMode
        self.maxSize = min(max(maxSize, 1024), Self.hardMaxSize)
        self.timeout = min(max(timeout, 0.2), Self.hardMaxTimeoutSeconds)
        self.scriptPath = scriptPath
        self.inlineScript = inlineScript
        self.argument = argument
    }
}

/// Parsed `[MITM]` hostname directives.
nonisolated struct ParsedMitMDirective: Codable, Equatable, Sendable {
    enum MergeMode: String, Codable, Sendable {
        case append
        case insert
        case replace
    }

    var mode: MergeMode = .append
    var hostnames: [String] = []
    var rejectedHostnames: [String] = []
}

/// Complete structured output of parsing a `.lcmodule` / `.sgmodule` file.
nonisolated struct ParsedModuleDocument: Equatable, Sendable {
    var name: String
    var description: String
    var version: String?
    var author: String?
    var defaultArguments: [String: String]
    var argumentDescriptions: [String: String]
    var rules: [String]
    var urlRewrites: [ParsedRewriteRule.URLRewrite]
    var headerRewrites: [ParsedRewriteRule.HeaderRewrite]
    var mapLocals: [ParsedRewriteRule.MapLocal]
    var scripts: [ParsedScriptRule]
    var mitm: ParsedMitMDirective
    var warnings: [String]

    var summary: ParsedSummary {
        ParsedSummary(
            ruleCount: rules.count,
            urlRewriteCount: urlRewrites.count,
            headerRewriteCount: headerRewrites.count,
            mapLocalCount: mapLocals.count,
            scriptCount: scripts.count,
            mitmHostCount: mitm.hostnames.filter { !$0.hasPrefix("-") }.count,
            warningCount: warnings.count
        )
    }
}

/// Plaintext HTTP transaction captured by the MitM engine when `captureTraffic`
/// is enabled. Retained strictly in an in-memory ring buffer (default 100 entries).
nonisolated struct HTTPTransactionRecord: Identifiable, Codable, Equatable, Sendable {
    static let maxBodyPreviewBytes = 64 * 1024

    let id: UUID
    let timestamp: Date
    let method: String
    let url: String
    let host: String
    let statusCode: Int?
    let durationMs: Int
    let outbound: String
    let matchedRewrite: String?
    let matchedScript: String?
    let requestHeaders: [String: String]
    let responseHeaders: [String: String]
    let requestBodyPreview: Data?  // 截断上限 64 KB（仅用于 UI 预览）
    let responseBodyPreview: Data? // 截断上限 64 KB

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: String,
        url: String,
        host: String,
        statusCode: Int? = nil,
        durationMs: Int = 0,
        outbound: String = "DIRECT",
        matchedRewrite: String? = nil,
        matchedScript: String? = nil,
        requestHeaders: [String: String] = [:],
        responseHeaders: [String: String] = [:],
        requestBodyPreview: Data? = nil,
        responseBodyPreview: Data? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.url = url
        self.host = host
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.outbound = outbound
        self.matchedRewrite = matchedRewrite
        self.matchedScript = matchedScript
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.requestBodyPreview = requestBodyPreview.map { Data($0.prefix(Self.maxBodyPreviewBytes)) }
        self.responseBodyPreview = responseBodyPreview.map { Data($0.prefix(Self.maxBodyPreviewBytes)) }
    }

    init(from tunnel: MitMTunnelTransaction) {
        self.init(
            id: tunnel.id,
            timestamp: tunnel.timestamp,
            method: tunnel.method,
            url: tunnel.url,
            host: tunnel.host,
            statusCode: tunnel.statusCode,
            durationMs: tunnel.durationMs,
            outbound: tunnel.outbound,
            matchedRewrite: tunnel.matchedRewrite,
            matchedScript: tunnel.matchedScript,
            requestHeaders: tunnel.requestHeaders,
            responseHeaders: tunnel.responseHeaders,
            requestBodyPreview: tunnel.requestBodyPreview,
            responseBodyPreview: tunnel.responseBodyPreview
        )
    }

    var isModified: Bool {
        matchedRewrite != nil || matchedScript != nil
    }
}
