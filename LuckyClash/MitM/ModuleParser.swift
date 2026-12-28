import Foundation

/// Parses `.lcmodule` and Surge `.sgmodule`-compatible INI module files into
/// structured rules, rewrites, scripts, and MitM directives.
nonisolated enum ModuleParser {
    private enum Section: String {
        case none
        case rule = "rule"
        case urlRewrite = "url rewrite"
        case headerRewrite = "header rewrite"
        case mapLocal = "map local"
        case script = "script"
        case mitm = "mitm"
    }

    /// Parses `rawContent`, rendering `{{{argName}}}` placeholders with default
    /// values overridden by `argumentOverrides`.
    static func parse(
        _ rawContent: String,
        argumentOverrides: [String: String] = [:]
    ) -> ParsedModuleDocument {
        let lines = rawContent.components(separatedBy: .newlines)

        // Pass 1: Extract metadata headers (`#!name`, `#!desc`, `#!arguments`, etc.)
        var name = "未命名模块"
        var description = ""
        var version: String?
        var author: String?
        var defaultArguments: [String: String] = [:]
        var argumentDescriptions: [String: String] = [:]

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#!") else { continue }
            let body = String(line.dropFirst(2))
            guard let eqIndex = body.firstIndex(of: "=") else { continue }
            let key = body[..<eqIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = body[body.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "name":
                if !value.isEmpty { name = value }
            case "desc", "description":
                description = value
            case "version":
                if !value.isEmpty { version = value }
            case "author":
                if !value.isEmpty { author = value }
            case "arguments":
                defaultArguments = parseArgumentsHeader(value)
            case "arguments-desc":
                argumentDescriptions = parseArgumentsDescHeader(value)
            default:
                break
            }
        }

        // Merge effective arguments and render `{{{argName}}}` placeholders.
        var effectiveArgs = defaultArguments
        for (k, v) in argumentOverrides {
            effectiveArgs[k] = v
        }
        let renderedContent = substituteArguments(in: rawContent, arguments: effectiveArgs)

        // Pass 2: Parse INI sections on rendered content.
        var currentSection: Section = .none
        var rules: [String] = []
        var urlRewrites: [ParsedRewriteRule.URLRewrite] = []
        var headerRewrites: [ParsedRewriteRule.HeaderRewrite] = []
        var mapLocals: [ParsedRewriteRule.MapLocal] = []
        var scripts: [ParsedScriptRule] = []
        var mitmDirective = ParsedMitMDirective()
        var warnings: [String] = []

        for (index, rawLine) in renderedContent.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("//") {
                continue
            }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                let title = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                currentSection = Section(rawValue: title) ?? .none
                continue
            }

            switch currentSection {
            case .none:
                break
            case .rule:
                rules.append(line)
            case .urlRewrite:
                if let rule = parseURLRewrite(line) {
                    urlRewrites.append(rule)
                } else {
                    warnings.append("第 \(index + 1) 行 URL Rewrite 语法无法识别：\(line)")
                }
            case .headerRewrite:
                if let rule = parseHeaderRewrite(line) {
                    headerRewrites.append(rule)
                } else {
                    warnings.append("第 \(index + 1) 行 Header Rewrite 语法无法识别：\(line)")
                }
            case .mapLocal:
                if let rule = parseMapLocal(line) {
                    mapLocals.append(rule)
                } else {
                    warnings.append("第 \(index + 1) 行 Map Local 语法无法识别：\(line)")
                }
            case .script:
                if let script = parseScript(line) {
                    scripts.append(script)
                } else {
                    warnings.append("第 \(index + 1) 行 Script 语法无法识别或暂不支持：\(line)")
                }
            case .mitm:
                parseMitMLine(line, into: &mitmDirective, warnings: &warnings)
            }
        }

        return ParsedModuleDocument(
            name: name,
            description: description,
            version: version,
            author: author,
            defaultArguments: defaultArguments,
            argumentDescriptions: argumentDescriptions,
            rules: rules,
            urlRewrites: urlRewrites,
            headerRewrites: headerRewrites,
            mapLocals: mapLocals,
            scripts: scripts,
            mitm: mitmDirective,
            warnings: warnings
        )
    }

    static func substituteArguments(in text: String, arguments: [String: String]) -> String {
        guard !arguments.isEmpty, text.contains("{{{") else { return text }
        var result = text
        for (key, value) in arguments {
            result = result.replacingOccurrences(of: "{{{\(key)}}}", with: value)
        }
        return result
    }

    /// Creates a `RewriteModule` directly from raw `.lcmodule` / `.sgmodule` text.
    static func makeModule(
        from rawContent: String,
        sourceURL: URL? = nil,
        enabled: Bool = true
    ) -> RewriteModule {
        let parsed = parse(rawContent)
        return RewriteModule(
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
    }

    // MARK: - Metadata Header Parsing

    private static func parseArgumentsHeader(_ raw: String) -> [String: String] {
        var args: [String: String] = [:]
        for item in splitCommaRespectingQuotes(raw) {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let value = unquote(String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
            if !key.isEmpty {
                args[key] = value
            }
        }
        return args
    }

    private static func parseArgumentsDescHeader(_ raw: String) -> [String: String] {
        var descs: [String: String] = [:]
        for item in raw.split(separator: ";") {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                descs[key] = value
            }
        }
        return descs
    }

    // MARK: - [URL Rewrite]

    private static func parseURLRewrite(_ line: String) -> ParsedRewriteRule.URLRewrite? {
        let tokens = tokenizeShellLine(line)
        guard tokens.count >= 2 else { return nil }
        let pattern = tokens[0]
        guard (try? NSRegularExpression(pattern: pattern)) != nil else { return nil }

        if tokens.count == 2 {
            guard let action = ParsedRewriteRule.URLAction(rawValue: tokens[1].lowercased()) else {
                return nil
            }
            return ParsedRewriteRule.URLRewrite(pattern: pattern, replacement: "-", action: action)
        }

        let replacement = tokens[1]
        let actionRaw = tokens[2].lowercased()
        guard let action = ParsedRewriteRule.URLAction(rawValue: actionRaw) else {
            return nil
        }
        return ParsedRewriteRule.URLRewrite(pattern: pattern, replacement: replacement, action: action)
    }

    // MARK: - [Header Rewrite]

    private static func parseHeaderRewrite(_ line: String) -> ParsedRewriteRule.HeaderRewrite? {
        let tokens = tokenizeShellLine(line)
        guard tokens.count >= 4 else { return nil }

        guard let scope = ParsedRewriteRule.HeaderScope(rawValue: tokens[0].lowercased()) else {
            return nil
        }
        let pattern = tokens[1]
        guard (try? NSRegularExpression(pattern: pattern)) != nil else { return nil }

        guard let action = ParsedRewriteRule.HeaderAction(rawValue: tokens[2].lowercased()) else {
            return nil
        }
        let headerName = tokens[3]
        guard !headerName.isEmpty else { return nil }

        switch action {
        case .delete:
            return ParsedRewriteRule.HeaderRewrite(
                scope: scope,
                pattern: pattern,
                action: .delete,
                headerName: headerName
            )
        case .add:
            guard tokens.count >= 5 else { return nil }
            return ParsedRewriteRule.HeaderRewrite(
                scope: scope,
                pattern: pattern,
                action: .add,
                headerName: headerName,
                replacementValue: tokens[4]
            )
        case .replace:
            guard tokens.count >= 5 else { return nil }
            if tokens.count >= 6 {
                return ParsedRewriteRule.HeaderRewrite(
                    scope: scope,
                    pattern: pattern,
                    action: .replace,
                    headerName: headerName,
                    matchValue: tokens[4],
                    replacementValue: tokens[5]
                )
            }
            return ParsedRewriteRule.HeaderRewrite(
                scope: scope,
                pattern: pattern,
                action: .replace,
                headerName: headerName,
                replacementValue: tokens[4]
            )
        case .replaceRegex:
            guard tokens.count >= 6 else { return nil }
            guard (try? NSRegularExpression(pattern: tokens[4])) != nil else { return nil }
            return ParsedRewriteRule.HeaderRewrite(
                scope: scope,
                pattern: pattern,
                action: .replaceRegex,
                headerName: headerName,
                matchValue: tokens[4],
                replacementValue: tokens[5]
            )
        }
    }

    // MARK: - [Map Local]

    private static func parseMapLocal(_ line: String) -> ParsedRewriteRule.MapLocal? {
        let tokens = tokenizeShellLine(line)
        guard tokens.count >= 2 else { return nil }

        let pattern = tokens[0]
        guard (try? NSRegularExpression(pattern: pattern)) != nil else { return nil }

        var dataType = "text"
        var data = ""
        var statusCode = 200
        var headers: [String: String] = [:]

        for token in tokens.dropFirst() {
            guard let eq = token.firstIndex(of: "=") else { continue }
            let key = token[..<eq].lowercased()
            let value = unquote(String(token[token.index(after: eq)...]))
            switch key {
            case "data-type":
                dataType = value.lowercased()
            case "data":
                data = value
            case "status-code":
                if let parsed = Int(value), (100...599).contains(parsed) {
                    statusCode = parsed
                }
            case "header":
                // Supports single "Key: Value" or pipe-delimited "K1: V1|K2: V2"
                for pair in value.split(separator: "|") {
                    guard let colon = pair.firstIndex(of: ":") else { continue }
                    let hKey = pair[..<colon].trimmingCharacters(in: .whitespaces)
                    let hVal = pair[pair.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !hKey.isEmpty {
                        headers[hKey] = hVal
                    }
                }
            default:
                break
            }
        }

        return ParsedRewriteRule.MapLocal(
            pattern: pattern,
            dataType: dataType,
            data: data,
            statusCode: statusCode,
            headers: headers
        )
    }

    // MARK: - [Script]

    private static func parseScript(_ line: String) -> ParsedScriptRule? {
        guard let eqIndex = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
        let rhs = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !rhs.isEmpty else { return nil }

        var params: [String: String] = [:]
        for item in splitCommaRespectingBracketsAndQuotes(rhs) {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let kvEq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<kvEq].trimmingCharacters(in: .whitespaces).lowercased()
            let rawVal = String(trimmed[trimmed.index(after: kvEq)...]).trimmingCharacters(in: .whitespaces)
            params[key] = unquote(rawVal)
        }

        guard let typeRaw = params["type"]?.lowercased(),
              let scriptType = ParsedScriptRule.ScriptType(rawValue: typeRaw) else {
            return nil
        }

        let pattern = params["pattern"] ?? ""
        if scriptType != .generic {
            guard !pattern.isEmpty, (try? NSRegularExpression(pattern: pattern)) != nil else {
                return nil
            }
        }

        let requiresBody = parseBool(params["requires-body"])
        let binaryBodyMode = parseBool(params["binary-body-mode"])
        let maxSize = params["max-size"].flatMap(Int.init) ?? ParsedScriptRule.defaultMaxSize
        let timeout = params["timeout"].flatMap(Double.init) ?? ParsedScriptRule.defaultTimeoutSeconds
        let scriptPath = params["script-path"]
        let inlineScript = params["script-body"]
        let argument = params["argument"] ?? ""

        return ParsedScriptRule(
            name: name,
            type: scriptType,
            pattern: pattern,
            requiresBody: requiresBody,
            binaryBodyMode: binaryBodyMode,
            maxSize: maxSize,
            timeout: timeout,
            scriptPath: scriptPath,
            inlineScript: inlineScript,
            argument: argument
        )
    }

    // MARK: - [MITM]

    private static func parseMitMLine(
        _ line: String,
        into directive: inout ParsedMitMDirective,
        warnings: inout [String]
    ) {
        guard let eqIndex = line.firstIndex(of: "=") else { return }
        let key = line[..<eqIndex].trimmingCharacters(in: .whitespaces).lowercased()
        guard key == "hostname" else { return }

        var rhs = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        if rhs.hasPrefix("%APPEND%") {
            directive.mode = .append
            rhs = String(rhs.dropFirst("%APPEND%".count)).trimmingCharacters(in: .whitespaces)
        } else if rhs.hasPrefix("%INSERT%") {
            directive.mode = .insert
            rhs = String(rhs.dropFirst("%INSERT%".count)).trimmingCharacters(in: .whitespaces)
        } else {
            directive.mode = .replace
        }

        for token in rhs.split(separator: ",") {
            let entry = token.trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty else { continue }
            switch PinningGuard.validateHostnamePattern(entry) {
            case .valid(let normalized, _):
                if !directive.hostnames.contains(normalized) {
                    directive.hostnames.append(normalized)
                }
            case .rejected(let reason):
                directive.rejectedHostnames.append(entry)
                warnings.append("已拒绝非法 MitM 域名「\(entry)」：\(reason)")
            }
        }
    }

    // MARK: - Tokenizers

    private static func parseBool(_ raw: String?) -> Bool {
        guard let raw = raw?.lowercased() else { return false }
        return raw == "1" || raw == "true" || raw == "yes"
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2 else { return s }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            let inner = String(s.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return s
    }

    /// Splits a whitespace-delimited directive line while preserving quoted
    /// strings (including `key="value with spaces"`).
    private static func tokenizeShellLine(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false

        for ch in line {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote == "\"" {
                escaped = true
                continue
            }
            if let q = quote {
                current.append(ch)
                if ch == q {
                    quote = nil
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(unquoteIfWholeToken(current))
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            tokens.append(unquoteIfWholeToken(current))
        }
        return tokens
    }

    private static func unquoteIfWholeToken(_ token: String) -> String {
        if (token.hasPrefix("\"") && token.hasSuffix("\"")) || (token.hasPrefix("'") && token.hasSuffix("'")) {
            return unquote(token)
        }
        return token
    }

    private static func splitCommaRespectingQuotes(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false

        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote != nil {
                escaped = true
                current.append(ch)
                continue
            }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                continue
            }
            if ch == "," {
                parts.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }

    private static func splitCommaRespectingBracketsAndQuotes(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var bracketDepth = 0
        var braceDepth = 0

        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote != nil {
                escaped = true
                current.append(ch)
                continue
            }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
                continue
            }
            switch ch {
            case "[": bracketDepth += 1; current.append(ch)
            case "]": bracketDepth = max(0, bracketDepth - 1); current.append(ch)
            case "{": braceDepth += 1; current.append(ch)
            case "}": braceDepth = max(0, braceDepth - 1); current.append(ch)
            case "," where bracketDepth == 0 && braceDepth == 0:
                parts.append(current)
                current = ""
            default:
                current.append(ch)
            }
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }
}

// MARK: - Swift-Side Native Rewrite Engine (Parity with Go Engine + Unit Testable)

/// Evaluates native URL Rewrite, Header Rewrite, and Map Local rules with the
/// exact priority order documented in `design.md`:
/// 1. URL Rewrite -> 2. Map Local -> 3. Header Rewrite (`http-request` / `http-response`).
nonisolated enum NativeRewriteEngine {
    struct ShortCircuitResponse: Equatable, Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
        let matchedRule: String
    }

    enum RequestOutcome: Equatable, Sendable {
        case shortCircuit(ShortCircuitResponse)
        case forward(url: String, headers: [String: String], matchedRule: String?)
    }

    private static let transparent1x1GIF = Data([
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00,
        0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0x21,
        0xf9, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 0x2c, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02, 0x44,
        0x01, 0x00, 0x3b,
    ])

    static func evaluateRequest(
        url rawURL: String,
        headers rawHeaders: [String: String],
        urlRewrites: [ParsedRewriteRule.URLRewrite],
        mapLocals: [ParsedRewriteRule.MapLocal],
        headerRewrites: [ParsedRewriteRule.HeaderRewrite]
    ) -> RequestOutcome {
        var currentURL = rawURL
        var matched: String?

        // 1. URL Rewrite
        for rule in urlRewrites {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(currentURL.startIndex..., in: currentURL)
            guard regex.firstMatch(in: currentURL, range: range) != nil else { continue }

            let label = "URLRewrite (\(rule.action.rawValue))"
            switch rule.action {
            case .redirect302:
                let target = regex.stringByReplacingMatches(in: currentURL, range: range, withTemplate: rule.replacement)
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 302,
                    headers: ["Location": target],
                    body: Data(),
                    matchedRule: label
                ))
            case .redirect307:
                let target = regex.stringByReplacingMatches(in: currentURL, range: range, withTemplate: rule.replacement)
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 307,
                    headers: ["Location": target],
                    body: Data(),
                    matchedRule: label
                ))
            case .reject:
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 403,
                    headers: [:],
                    body: Data(),
                    matchedRule: label
                ))
            case .reject200:
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "text/plain"],
                    body: Data(),
                    matchedRule: label
                ))
            case .rejectImg:
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "image/gif"],
                    body: transparent1x1GIF,
                    matchedRule: label
                ))
            case .rejectDict:
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data("{}".utf8),
                    matchedRule: label
                ))
            case .rejectArray:
                return .shortCircuit(ShortCircuitResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data("[]".utf8),
                    matchedRule: label
                ))
            case .header:
                currentURL = regex.stringByReplacingMatches(in: currentURL, range: range, withTemplate: rule.replacement)
                matched = label
            }
            break
        }

        // 2. Map Local
        for rule in mapLocals {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(currentURL.startIndex..., in: currentURL)
            guard regex.firstMatch(in: currentURL, range: range) != nil else { continue }
            let body: Data
            if rule.dataType.lowercased() == "base64", let decoded = Data(base64Encoded: rule.data) {
                body = decoded
            } else {
                body = Data(rule.data.utf8)
            }
            return .shortCircuit(ShortCircuitResponse(
                statusCode: rule.statusCode,
                headers: rule.headers,
                body: body,
                matchedRule: "MapLocal"
            ))
        }

        // 3. Request Header Rewrite
        var headers = rawHeaders
        if let headerLabel = applyHeaderRewrites(
            scope: .httpRequest,
            url: currentURL,
            headers: &headers,
            rules: headerRewrites
        ), matched == nil {
            matched = headerLabel
        }

        return .forward(url: currentURL, headers: headers, matchedRule: matched)
    }

    static func evaluateResponseHeaders(
        url: String,
        headers: inout [String: String],
        rules: [ParsedRewriteRule.HeaderRewrite]
    ) -> String? {
        applyHeaderRewrites(scope: .httpResponse, url: url, headers: &headers, rules: rules)
    }

    private static func applyHeaderRewrites(
        scope: ParsedRewriteRule.HeaderScope,
        url: String,
        headers: inout [String: String],
        rules: [ParsedRewriteRule.HeaderRewrite]
    ) -> String? {
        var matched: String?
        for rule in rules where rule.scope == scope {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let urlRange = NSRange(url.startIndex..., in: url)
            guard regex.firstMatch(in: url, range: urlRange) != nil else { continue }

            let existingKey = headers.keys.first { $0.caseInsensitiveCompare(rule.headerName) == .orderedSame }
            let targetKey = existingKey ?? rule.headerName

            switch rule.action {
            case .add:
                if let val = rule.replacementValue {
                    if let existing = headers[targetKey], !existing.isEmpty {
                        headers[targetKey] = "\(existing), \(val)"
                    } else {
                        headers[targetKey] = val
                    }
                }
            case .replace:
                if let matchVal = rule.matchValue, !matchVal.isEmpty {
                    if let current = headers[targetKey] {
                        headers[targetKey] = current.replacingOccurrences(of: matchVal, with: rule.replacementValue ?? "")
                    }
                } else if let val = rule.replacementValue {
                    headers[targetKey] = val
                }
            case .replaceRegex:
                if let matchPattern = rule.matchValue,
                   let valRegex = try? NSRegularExpression(pattern: matchPattern),
                   let current = headers[targetKey] {
                    let range = NSRange(current.startIndex..., in: current)
                    headers[targetKey] = valRegex.stringByReplacingMatches(
                        in: current,
                        range: range,
                        withTemplate: rule.replacementValue ?? ""
                    )
                }
            case .delete:
                if let existingKey {
                    headers.removeValue(forKey: existingKey)
                }
            }

            if matched == nil {
                matched = "HeaderRewrite (\(rule.action.rawValue))"
            }
        }
        return matched
    }
}
