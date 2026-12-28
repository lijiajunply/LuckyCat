import Foundation

nonisolated enum AIRedactor {
    private static let secretPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?i)(password|passwd|pwd|token|secret|api[_-]?key|auth)\s*[:=]\s*[^\s,&;"']+"#),
        try! NSRegularExpression(pattern: #"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+"#),
        try! NSRegularExpression(pattern: #"(?i)Basic\s+[A-Za-z0-9+/=]+"#),
    ]

    private static let privateIPPattern = try! NSRegularExpression(
        pattern: #"\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b"#
    )

    private static let userHomePattern = try! NSRegularExpression(
        pattern: #"/Users/[^/\s]+"#
    )

    /// Strips path tokens and query parameters from subscription URLs.
    static func redactSubscriptionURL(_ url: URL?) -> String? {
        guard let url else { return nil }
        guard let scheme = url.scheme, let host = url.host() else {
            return "[redacted-url]"
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)/[redacted]"
        }
        return "\(scheme)://\(host)/[redacted]"
    }

    static func redactLogPayload(_ text: String, strict: Bool) -> String {
        var result = text
        for regex in secretPatterns {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "[REDACTED]")
        }
        if strict {
            let ipRange = NSRange(result.startIndex..., in: result)
            result = privateIPPattern.stringByReplacingMatches(in: result, range: ipRange, withTemplate: "[LAN-IP]")
            let homeRange = NSRange(result.startIndex..., in: result)
            result = userHomePattern.stringByReplacingMatches(in: result, range: homeRange, withTemplate: "/Users/[redacted]")
        }
        return result
    }

    static func redactProcessPath(_ path: String, strict: Bool) -> String {
        guard !path.isEmpty else { return "" }
        if strict {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        let range = NSRange(path.startIndex..., in: path)
        return userHomePattern.stringByReplacingMatches(in: path, range: range, withTemplate: "/Users/[redacted]")
    }

    static func redactSourceIP(_ ip: String, strict: Bool) -> String {
        guard !ip.isEmpty else { return "" }
        return strict ? "[redacted]" : ip
    }

    #if os(macOS)
    static func summarizeArguments(_ arguments: [String: AIJSONValue]) -> String {
        guard !arguments.isEmpty else { return "{}" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(AIJSONValue.object(arguments)),
              var text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        text = redactLogPayload(text, strict: false)
        if text.count > 240 {
            return String(text.prefix(237)) + "..."
        }
        return text
    }
    #endif
}
