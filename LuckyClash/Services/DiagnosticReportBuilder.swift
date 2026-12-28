import Clash
import Foundation

nonisolated struct DiagnosticReport: Codable, Equatable, Sendable {
    struct RecordEntry: Codable, Equatable, Sendable {
        let timestamp: String
        let event: String
    }

    let generatedAt: String
    let platform: String
    let osVersion: String
    let appVersion: String
    let coreVersion: String
    let startupExplanation: String
    let memoryFootprintBytes: UInt64?
    let oomEventCount: Int
    let crashEventCount: Int
    let pathChangeHistory: [RecordEntry]
    let records: [RecordEntry]
}

nonisolated enum DiagnosticReportBuilder {
    static let maximumExportedRecords = 200

    private static let urlCredentialPattern = try! NSRegularExpression(
        pattern: #"(?i)\b([a-z][a-z0-9+.-]*://)([^/\s:@]+):([^/\s@]+)@"#
    )

    private static let urlQueryPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(https?://[^\s?#"']+)\?[^\s#"']+"#
    )

    private static let extraSecretPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(uuid|private[_-]?key|preshared[_-]?key|proxy[_-]?password|share[_-]?password)\s*[:=]\s*[^\s,&;"']+"#
    )

    private static let shareProxyLinkPattern = try! NSRegularExpression(
        pattern: #"(?i)\b((?:ss|ssr|vmess|vless|trojan|hysteria2?|tuic)://)[^\s"'<>]+"#
    )

    private static let pemPrivateKeyPattern = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )

    private static let cookieHeaderPattern = try! NSRegularExpression(
        pattern: #"(?i)\b((?:set-)?cookie)\s*:\s*[^\r\n]+"#
    )

    static func build(
        records: [DiagnosticRecord],
        memoryFootprintBytes: UInt64? = nil,
        startupExplanation: String? = nil,
        platform: String = defaultPlatform,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        appVersion: String = defaultAppVersion,
        coreVersion: String = ClashVersion(),
        now: Date = .now
    ) -> DiagnosticReport {
        let recent = Array(records.suffix(maximumExportedRecords))
        let redactedEntries = recent.map { record in
            DiagnosticReport.RecordEntry(
                timestamp: record.timestamp.formatted(.iso8601),
                event: redact(record.event)
            )
        }

        let rawStartup = (startupExplanation ?? ClashExplainLastStartup())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let redactedStartup = rawStartup.isEmpty ? "无记录" : redact(rawStartup)

        let oomCount = redactedEntries.filter { isOOMEvent($0.event) }.count
        let crashCount = redactedEntries.filter { isCrashEvent($0.event) }.count
        let pathHistory = redactedEntries.filter { isPathChangeEvent($0.event) }

        return DiagnosticReport(
            generatedAt: now.formatted(.iso8601),
            platform: platform,
            osVersion: osVersion,
            appVersion: appVersion,
            coreVersion: coreVersion.isEmpty ? "unknown" : coreVersion,
            startupExplanation: redactedStartup,
            memoryFootprintBytes: memoryFootprintBytes,
            oomEventCount: oomCount,
            crashEventCount: crashCount,
            pathChangeHistory: pathHistory,
            records: redactedEntries
        )
    }

    static func buildMarkdown(from report: DiagnosticReport) -> String {
        var lines: [String] = [
            "# LuckyClash 真机验收诊断报告",
            "",
            "## 基本环境",
            "- 生成时间：\(report.generatedAt)",
            "- 平台：\(report.platform)",
            "- 系统版本：\(report.osVersion)",
            "- App 版本：\(report.appVersion)",
            "- 内核版本：\(report.coreVersion)",
            "",
            "## 启动与内存取证",
            "- 最近启动解释：\(report.startupExplanation)",
            "- 当前内核内存：\(formattedMemory(report.memoryFootprintBytes))",
            "- 内存压力 / OOM 记录数：\(report.oomEventCount)",
            "- Go 崩溃记录数：\(report.crashEventCount)",
            "",
            "## 网络路径变更历史（\(report.pathChangeHistory.count) 条）",
        ]

        if report.pathChangeHistory.isEmpty {
            lines.append("- 暂无网络路径变更记录")
        } else {
            for entry in report.pathChangeHistory {
                lines.append("- `\(entry.timestamp)` \(entry.event)")
            }
        }

        lines.append("")
        lines.append("## 最近诊断事件（\(report.records.count) 条，已脱敏）")
        if report.records.isEmpty {
            lines.append("- 暂无诊断记录")
        } else {
            for entry in report.records {
                lines.append("- `\(entry.timestamp)` \(entry.event)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func buildJSON(from report: DiagnosticReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(report)
    }

    /// Strips subscription query parameters, proxy share credentials, node secrets,
    /// and bearer/basic tokens so exported bundles never leak user secrets.
    static func redact(_ text: String) -> String {
        var result = AIRedactor.redactLogPayload(text, strict: false)
        result = replace(urlCredentialPattern, in: result, with: "$1[REDACTED]@")
        result = replace(urlQueryPattern, in: result, with: "$1?[REDACTED]")
        result = replace(extraSecretPattern, in: result, with: "$1=[REDACTED]")
        result = replace(shareProxyLinkPattern, in: result, with: "$1[REDACTED]")
        result = replace(pemPrivateKeyPattern, in: result, with: "[REDACTED-PRIVATE-KEY]")
        result = replace(cookieHeaderPattern, in: result, with: "$1: [REDACTED]")
        return result
    }

    static func formattedMemory(_ bytes: UInt64?) -> String {
        guard let bytes else { return "未采集（未连接或未开启监控）" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func isOOMEvent(_ event: String) -> Bool {
        let lower = event.lowercased()
        return lower.contains("oom") || event.contains("内存压力") || lower.contains("jetsam")
    }

    private static func isCrashEvent(_ event: String) -> Bool {
        let lower = event.lowercased()
        return lower.contains("crash") || lower.contains("panic") || event.contains("崩溃")
    }

    private static func isPathChangeEvent(_ event: String) -> Bool {
        let lower = event.lowercased()
        return event.contains("网络") || event.contains("切网") || event.contains("接口")
            || lower.contains("path") || lower.contains("interface") || lower.contains("wifi")
            || lower.contains("cellular")
    }

    private static var defaultPlatform: String {
        #if os(macOS)
        "macOS"
        #else
        "iOS"
        #endif
    }

    private static var defaultAppVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}
