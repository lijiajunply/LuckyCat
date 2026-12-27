#if os(macOS)
import AppKit
import SwiftUI

struct MacAIControlSettingsView: View {
    let services: AppServices
    @State private var token: String = MacAIControlAuth.loadOrCreateToken()
    @State private var copiedHint: String?
    @State private var rollbackError: String?

    private var policy: AIControlPolicy { services.aiControl.policy }
    private var auditLog: AIControlAuditLog { services.aiControl.auditLog }

    private var bridgeBinaryPath: String {
        let bundled = Bundle.main.bundleURL
            .appending(path: "Contents/MacOS/luckyclash-mcp").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return "/Applications/LuckyClash.app/Contents/MacOS/luckyclash-mcp"
    }

    var body: some View {
        Form {
            Section("外部 AI 调控服务（MCP）") {
                Toggle("启用本地 AI 调控服务", isOn: Binding(
                    get: { policy.isMCPEnabled },
                    set: { enabled in
                        policy.isMCPEnabled = enabled
                        services.syncAIControlServer()
                    }
                ))
                LabeledContent("服务状态") {
                    Text(services.aiServerRunning ? "运行中" : "已停止")
                        .foregroundStyle(services.aiServerRunning ? .green : .secondary)
                }
                if let error = services.aiServerError {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
                LabeledContent("监听套接字") {
                    Text(services.aiSocketPath)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
            }

            Section("安全策略与脱敏") {
                Toggle("L1 运行时操作免弹窗确认（切节点/切模式/测速等）", isOn: Binding(
                    get: { policy.allowRuntimeWithoutConfirmation },
                    set: { policy.allowRuntimeWithoutConfirmation = $0 }
                ))
                Text("L2 持久配置变更（如修改覆写规则）始终强制弹窗确认，并在变更前自动保留回滚快照。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("严格脱敏模式（隐藏进程路径与局域网源 IP）", isOn: Binding(
                    get: { policy.strictRedaction },
                    set: { policy.strictRedaction = $0 }
                ))
            }

            Section("访问凭据与客户端配置") {
                LabeledContent("Bearer Token") {
                    HStack(spacing: 8) {
                        Text(String(token.prefix(8)) + "••••••••" + String(token.suffix(6)))
                            .font(.caption.monospaced())
                        Button("复制 Token") {
                            copyToClipboard(token, hint: "已复制 Token")
                        }
                        Button("轮换") {
                            token = MacAIControlAuth.rotateToken()
                            copiedHint = "已生成新 Token，请同步更新 MCP 客户端配置"
                        }
                    }
                }

                HStack(spacing: 12) {
                    Button("一键复制 MCP 配置 JSON") {
                        let json = MacAIControlAuth.mcpConfigJSON(
                            binaryPath: bridgeBinaryPath,
                            token: token,
                            socketPath: services.aiSocketPath
                        )
                        copyToClipboard(json, hint: "已复制 MCP 配置，可粘贴到 Claude Code / Cursor / Antigravity")
                    }
                    if let copiedHint {
                        Text(copiedHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("快照回滚") {
                if services.aiControl.snapshots.isEmpty {
                    Text("暂无 AI 变更快照")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(services.aiControl.snapshots.prefix(5)) { snapshot in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snapshot.summary).font(.body)
                                Text("\(snapshot.triggerTool) · \(snapshot.createdAt.formatted(date: .omitted, time: .standard))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("回滚到此状态") {
                                Task {
                                    do {
                                        try await services.aiControl.rollback(snapshotID: snapshot.id)
                                        rollbackError = nil
                                    } catch {
                                        rollbackError = error.localizedDescription
                                    }
                                }
                            }
                        }
                    }
                }
                if let rollbackError {
                    Text(rollbackError).foregroundStyle(.red).font(.caption)
                }
            }

            Section {
                if auditLog.entries.isEmpty {
                    Text("暂无 AI 调控记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(auditLog.entries.prefix(20)) { entry in
                        HStack(alignment: .top) {
                            Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(entry.succeeded ? .green : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.tool).font(.body.monospaced())
                                    Text(entry.riskLevel.rawValue)
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                    Spacer()
                                    Text("\(entry.durationMs) ms")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text("\(entry.timestamp.formatted(date: .omitted, time: .standard)) · \(entry.source.displayTitle) · \(entry.message)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("审计日志")
                    Spacer()
                    if !auditLog.entries.isEmpty {
                        Button("清空") { auditLog.clear() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                }
            }
        }
        .platformGroupedForm()
        .navigationTitle("AI 调控")
    }

    private func copyToClipboard(_ text: String, hint: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = hint
    }
}
#endif
