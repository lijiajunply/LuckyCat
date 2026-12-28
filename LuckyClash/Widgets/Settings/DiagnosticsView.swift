import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// Local diagnostics history and redacted validation report export, reachable from the settings page.
struct DiagnosticsView: View {
    let log: DiagnosticLog
    var vpn: PrototypeVPN? = nil
    @State private var showingClear = false
    @State private var exportNotice: String?

    private var report: DiagnosticReport {
        DiagnosticReportBuilder.build(
            records: log.records,
            memoryFootprintBytes: vpn?.network.memoryFootprint
        )
    }

    var body: some View {
        PlatformGroupedContent {
            Section("验收取证摘要") {
                LabeledContent("平台与系统", value: "\(report.platform) · \(report.osVersion)")
                LabeledContent("App / 内核版本", value: "\(report.appVersion) / \(report.coreVersion)")
                LabeledContent("当前内核内存", value: DiagnosticReportBuilder.formattedMemory(report.memoryFootprintBytes))
                LabeledContent("OOM / 崩溃记录", value: "\(report.oomEventCount) / \(report.crashEventCount)")
                VStack(alignment: .leading, spacing: 4) {
                    Text("最近启动解释")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                    Text(report.startupExplanation)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            Section {
                ShareLink(
                    item: DiagnosticReportBuilder.buildMarkdown(from: report),
                    subject: Text("LuckyClash 诊断报告"),
                    message: Text("已脱敏的 LuckyClash 真机验收诊断报告")
                ) {
                    Label("导出脱敏诊断包 (Markdown)", systemImage: "square.and.arrow.up")
                }
                #if os(macOS)
                Button {
                    saveReportPanel(asJSON: false)
                } label: {
                    Label("保存诊断报告 (.md)…", systemImage: "doc.text")
                }
                Button {
                    saveReportPanel(asJSON: true)
                } label: {
                    Label("保存诊断报告 (.json)…", systemImage: "curlybraces")
                }
                #endif
                if !log.records.isEmpty {
                    Button("清除记录", role: .destructive) { showingClear = true }
                }
            } footer: {
                Text("记录保留 7 天，最多 200 条。导出报告自动剥离订阅参数、节点密钥与局域网共享凭据。")
            }

            if let exportNotice {
                Section {
                    Text(exportNotice)
                        .font(.platformFootnote)
                        .foregroundStyle(.secondary)
                }
            }

            if log.records.isEmpty {
                Section("诊断记录") {
                    Text("暂无诊断记录。").foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(log.records.reversed()) { record in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.event)
                            Text(record.timestamp.formatted(date: .abbreviated, time: .standard))
                                .font(.platformCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("最近 \(log.records.count) 条")
                }
            }
        }
        .navigationTitle("本地诊断")
        .task { log.importTunnelEvents() }
        .alert("清除诊断记录？", isPresented: $showingClear) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) { log.clear() }
        } message: {
            Text("将删除本机保存的全部诊断记录。")
        }
    }

    #if os(macOS)
    private func saveReportPanel(asJSON: Bool) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = asJSON ? "LuckyClash-Diagnostics.json" : "LuckyClash-Diagnostics.md"
        panel.allowedContentTypes = asJSON ? [.json] : [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data: Data
            if asJSON {
                data = try DiagnosticReportBuilder.buildJSON(from: report)
            } else {
                data = Data(DiagnosticReportBuilder.buildMarkdown(from: report).utf8)
            }
            try data.write(to: url, options: .atomic)
            exportNotice = "已导出脱敏诊断包至：\(url.lastPathComponent)"
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }
    #endif
}

#if DEBUG
#Preview("本地诊断") {
    NavigationStack {
        DiagnosticsView(log: PreviewSamples.diagnosticLog())
    }
}
#endif
