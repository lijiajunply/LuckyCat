import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Plaintext HTTP transaction inspector shown when viewing MitM-decrypted traffic
/// from NetworkPage / MacNetworkView. Automatically redacts sensitive headers
/// (`Authorization`, `Cookie`, etc.) by default with explicit reveal toggles.
struct HTTPTransactionDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case overview = "概览"
        case request = "请求"
        case response = "响应"
        case scriptLogs = "脚本日志"

        var id: String { rawValue }
    }

    let transaction: HTTPTransactionRecord
    let scriptLogs: [MitMScriptLogEvent]
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Tab = .overview
    @State private var revealedHeaders: Set<String> = []
    @State private var prettyPrintJSON = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerSummaryCard
                Divider()
                Picker("视图", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                List {
                    switch selectedTab {
                    case .overview:
                        overviewSection
                    case .request:
                        headersSection(
                            title: "Request Headers (\(transaction.requestHeaders.count))",
                            headers: transaction.requestHeaders,
                            scopeKey: "req"
                        )
                        bodySection(title: "Request Body", data: transaction.requestBodyPreview)
                    case .response:
                        headersSection(
                            title: "Response Headers (\(transaction.responseHeaders.count))",
                            headers: transaction.responseHeaders,
                            scopeKey: "resp"
                        )
                        bodySection(title: "Response Body", data: transaction.responseBodyPreview)
                    case .scriptLogs:
                        scriptLogsSection
                    }
                }
            }
            .navigationTitle("HTTP 抓包详情")
            .platformInlineTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if let onClose { onClose() } else { dismiss() }
                    }
                }
            }
        }
    }

    // MARK: - Summary Header

    private var headerSummaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(transaction.method)
                    .font(.caption.weight(.bold).monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(Color.accentColor)

                Text(transaction.url)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                    .textSelection(.enabled)

                Spacer(minLength: 4)

                if let status = transaction.statusCode {
                    Text("\(status)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(statusColor(status).opacity(0.16), in: Capsule())
                        .foregroundStyle(statusColor(status))
                }
            }

            HStack(spacing: 10) {
                Label(transaction.outbound, systemImage: "arrow.triangle.branch")
                Text("耗时 \(transaction.durationMs) ms")
                    .monospacedDigit()
                if let rewrite = transaction.matchedRewrite {
                    Text("Rewrite: \(rewrite)")
                        .foregroundStyle(.orange)
                }
                if let script = transaction.matchedScript {
                    Text("Script: \(script)")
                        .foregroundStyle(.purple)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - Tabs

    private var overviewSection: some View {
        Section("基本信息") {
            LabeledContent("时间", value: transaction.timestamp.formatted(date: .omitted, time: .standard))
            LabeledContent("方法", value: transaction.method)
            LabeledContent("主机", value: transaction.host)
            LabeledContent("状态码", value: transaction.statusCode.map(String.init) ?? "—")
            LabeledContent("出口节点", value: transaction.outbound)
            LabeledContent("耗时", value: "\(transaction.durationMs) ms")
            if let rewrite = transaction.matchedRewrite {
                LabeledContent("命中 Rewrite", value: rewrite)
            }
            if let script = transaction.matchedScript {
                LabeledContent("命中 Script", value: script)
            }
        }
    }

    private func headersSection(title: String, headers: [String: String], scopeKey: String) -> some View {
        Section {
            if headers.isEmpty {
                Text("无 Headers")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(headers.keys.sorted(), id: \.self) { key in
                    let rawValue = headers[key] ?? ""
                    let sensitive = MitMHeaderRedactor.isSensitiveHeader(key)
                    let revealID = "\(scopeKey):\(key.lowercased())"
                    let isRevealed = revealedHeaders.contains(revealID)
                    let displayValue = (sensitive && !isRevealed) ? MitMHeaderRedactor.maskedValue(rawValue) : rawValue

                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(key)
                                    .font(.caption.weight(.semibold).monospaced())
                                if sensitive {
                                    Text(isRevealed ? "已显示敏感值" : "已自动脱敏")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text(displayValue)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 4)
                        if sensitive {
                            Button {
                                if isRevealed {
                                    revealedHeaders.remove(revealID)
                                } else {
                                    revealedHeaders.insert(revealID)
                                }
                            } label: {
                                Image(systemName: isRevealed ? "eye.slash" : "eye")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(isRevealed ? "隐藏敏感头" : "显示敏感头")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                if !headers.isEmpty {
                    Button("复制（已脱敏）") {
                        let safe = MitMHeaderRedactor.redactHeaders(headers)
                        let text = safe.keys.sorted().map { "\($0): \(safe[$0] ?? "")" }.joined(separator: "\n")
                        copyToClipboard(text)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func bodySection(title: String, data: Data?) -> some View {
        Section {
            if let data, !data.isEmpty {
                let formatted = formatBody(data, pretty: prettyPrintJSON)
                Text(formatted)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            } else {
                Text("无 Body 预览内容（空内容、未开启 Body 缓存或超出 64 KB 预览上限）。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                if let data, !data.isEmpty {
                    Text("\(title) (\(ImportSummary.bytes(UInt64(data.count))))")
                } else {
                    Text(title)
                }
                Spacer()
                if let data, !data.isEmpty {
                    Button(prettyPrintJSON ? "原始" : "格式化") {
                        prettyPrintJSON.toggle()
                    }
                    .font(.caption)
                    Button("复制") {
                        copyToClipboard(formatBody(data, pretty: prettyPrintJSON))
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var scriptLogsSection: some View {
        Section("关联脚本日志") {
            let related = scriptLogs.filter { entry in
                if let matched = transaction.matchedScript, !matched.isEmpty {
                    return entry.scriptName == matched
                }
                return entry.message.contains(transaction.host)
            }
            if related.isEmpty {
                Text("本次请求暂无脚本输出日志。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(related) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(entry.scriptName)
                                .font(.caption2.weight(.semibold))
                        }
                        Text(entry.message)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func statusColor(_ status: Int) -> Color {
        switch status {
        case 200..<300: .green
        case 300..<400: .blue
        case 400..<500: .orange
        default: .red
        }
    }

    private func formatBody(_ data: Data, pretty: Bool) -> String {
        if pretty,
           let obj = try? JSONSerialization.jsonObject(with: data),
           let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: formatted, encoding: .utf8) {
            return text
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return "<二进制数据 · \(data.count) 字节>\n" + data.prefix(256).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
