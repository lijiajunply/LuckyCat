import NetworkExtension
import SwiftUI

struct MacNetworkView: View {
    let vpn: PrototypeVPN
    @State private var feed = NetworkPage.Feed.connections
    @State private var search = ""
    @State private var selection: String?
    @State private var selectedTransactionID: UUID?
    @State private var connectionSort = [KeyPathComparator(\ClashConnection.destinationName)]
    @State private var requestSort = [KeyPathComparator(\NetworkStore.ClosedRequest.closedAt, order: .reverse)]
    @State private var logSort = [KeyPathComparator(\ClashLogEntry.date, order: .reverse)]
    @State private var pausedConnections: [ClashConnection]?
    @State private var pausedRequests: [NetworkStore.ClosedRequest]?
    @State private var pausedLogs: [ClashLogEntry]?
    @State private var level = NetworkPage.LevelFilter.all
    @State private var tag = ""
    @State private var changingLevel = false
    @State private var showingClear = false

    private var store: NetworkStore { vpn.network }
    private var paused: Bool { pausedConnections != nil }

    private func matches(_ value: ClashConnection) -> Bool {
        search.isEmpty || "\(value.destinationWithPort) \(value.outboundName) \(value.ruleSummary) \(value.metadata.process)"
            .localizedCaseInsensitiveContains(search)
    }

    private var connections: [ClashConnection] {
        (pausedConnections ?? store.connections).filter(matches).sorted(using: connectionSort)
    }

    private var requests: [NetworkStore.ClosedRequest] {
        (pausedRequests ?? store.requests).filter { matches($0.connection) }.sorted(using: requestSort)
    }

    private var logs: [ClashLogEntry] {
        (pausedLogs ?? store.logs).filter {
            level.matches($0.level) && (tag.isEmpty || $0.tag == tag)
                && (search.isEmpty || $0.payload.localizedCaseInsensitiveContains(search))
        }.sorted(using: logSort)
    }

    private var detail: ClashConnection? {
        (pausedConnections ?? store.connections).first { $0.id == selection }
            ?? (pausedRequests ?? store.requests).first { $0.id == selection }?.connection
    }

    private var currentRowCount: Int {
        switch feed {
        case .connections: connections.count
        case .requests: requests.count
        case .mitm: filteredTransactions.count
        case .logs: logs.count
        }
    }

    private var filteredTransactions: [HTTPTransactionRecord] {
        guard !search.isEmpty else { return vpn.mitm.transactions }
        return vpn.mitm.transactions.filter { tx in
            "\(tx.method) \(tx.url) \(tx.host) \(tx.outbound) \(tx.matchedRewrite ?? "") \(tx.matchedScript ?? "")"
                .localizedCaseInsensitiveContains(search)
        }
    }

    private var selectedTransaction: HTTPTransactionRecord? {
        guard let selectedTransactionID else { return nil }
        return vpn.mitm.transactions.first { $0.id == selectedTransactionID }
    }

    /// Enough to enable the button without filtering, sorting and formatting.
    private var hasExport: Bool {
        switch feed {
        case .connections: !(pausedConnections ?? store.connections).isEmpty
        case .requests: !(pausedRequests ?? store.requests).isEmpty
        case .mitm: !vpn.mitm.transactions.isEmpty
        case .logs: !(pausedLogs ?? store.logs).isEmpty
        }
    }

    private func exportText() -> String {
        if feed == .logs { return logs.map { "\($0.date.ISO8601Format()) [\($0.level.title)] \($0.payload)" }.joined(separator: "\n") }
        if feed == .mitm {
            return filteredTransactions.map { "\($0.timestamp.ISO8601Format())\t\($0.method)\t\($0.statusCode ?? 0)\t\($0.url)\t\($0.outbound)\t\($0.durationMs)ms" }.joined(separator: "\n")
        }
        let values = feed == .connections ? connections : requests.map(\.connection)
        return values.map { "\($0.destinationWithPort)\t\($0.outboundName)\t\($0.ruleSummary)\t↓\($0.download)\t↑\($0.upload)" }.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if feed == .logs {
                    logFilters
                    Divider()
                }

                ZStack {
                    switch feed {
                    case .connections: connectionsTable
                    case .requests: requestsTable
                    case .mitm: mitmTable
                    case .logs: logsTable
                    }

                    if currentRowCount == 0 {
                        emptyOverlay
                    }
                }

                Divider()
                statusBar
            }
            .background(MacSurface.canvas)
            .navigationTitle("网络")
            .searchable(text: $search, prompt: "搜索目标、节点、规则或日志")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("显示", selection: $feed) {
                        ForEach(NetworkPage.Feed.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 300)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        togglePause()
                    } label: {
                        Label(paused ? "继续显示" : "暂停显示", systemImage: paused ? "play.fill" : "pause.fill")
                    }
                    .help(paused ? "恢复实时刷新" : "暂停实时刷新")

                    ShareLink(item: NetworkExport { exportText() }, preview: SharePreview("LuckyClash \(feed.title)")) {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .help("导出当前列表")
                    .disabled(!hasExport)

                    if feed != .connections {
                        Button("清除", systemImage: "trash", role: .destructive) { showingClear = true }
                            .help("清除当前历史")
                    }
                }
            }
            .alert("清除当前历史？", isPresented: $showingClear) {
                Button("取消", role: .cancel) {}
                Button("清除", role: .destructive) {
                    if feed == .logs { store.clearLogs(); if paused { pausedLogs = [] } }
                    else if feed == .mitm { vpn.mitm.clearTransactions(); selectedTransactionID = nil }
                    else { store.clearRequests(); if paused { pausedRequests = [] } }
                }
            }
            .inspector(isPresented: Binding(
                get: { selection != nil || selectedTransaction != nil },
                set: { if !$0 { selection = nil; selectedTransactionID = nil } }
            )) {
                if let tx = selectedTransaction {
                    HTTPTransactionDetailView(
                        transaction: tx,
                        scriptLogs: vpn.mitm.scriptLogs,
                        onClose: { selectedTransactionID = nil }
                    )
                    .inspectorColumnWidth(min: 340, ideal: 420, max: 560)
                } else if let detail {
                    ConnectionDetailView(connection: detail, vpn: vpn, isInspector: true, onClose: { selection = nil })
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 420)
                }
            }
            .onChange(of: feed) { selection = nil; selectedTransactionID = nil }
        }
    }

    @ViewBuilder private var emptyOverlay: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
                .allowsHitTesting(false)
        } else if vpn.status != .connected {
            ContentUnavailableView(
                "VPN 未连接",
                systemImage: "waveform.path.ecg",
                description: Text("连接 VPN 后可在此实时查看活跃连接、请求历史与内核日志。")
            )
            .allowsHitTesting(false)
        } else {
            let title = switch feed {
            case .connections: "暂无活跃连接"
            case .requests: "暂无请求历史"
            case .mitm: "暂无 HTTP 抓包记录"
            case .logs: "暂无内核日志"
            }
            ContentUnavailableView(title, systemImage: "tray")
                .allowsHitTesting(false)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(vpn.status == .connected ? Color.green : Color.secondary.opacity(0.6))
                    .frame(width: 7, height: 7)
                Text(vpn.status == .connected ? "↓ \(bytes(store.downloadRate))/s · ↑ \(bytes(store.uploadRate))/s" : "VPN 已断开")
            }

            if let memory = store.memoryFootprint {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("内存 \(bytes(Int64(clamping: memory)))")
                    .foregroundStyle(.secondary)
            }

            Text("·")
                .foregroundStyle(.tertiary)
            Text("\(currentRowCount) 条\(feed.title)")
                .foregroundStyle(.secondary)

            if paused {
                MacPillBadge(text: "已暂停", color: .orange)
            }

            Spacer(minLength: 8)

            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .help("连接、请求与日志仅保存在内存中。导出内容可能包含访问目标，请谨慎分享。")
                .accessibilityLabel("数据仅保存在内存中")
        }
        .font(.caption)
        .monospacedDigit()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var connectionsTable: some View {
        Table(connections, selection: $selection, sortOrder: $connectionSort) {
            TableColumn("目标", value: \.destinationName)
            TableColumn("节点", value: \.outboundName).width(min: 110, ideal: 150)
            TableColumn("规则", value: \.ruleSummary).width(min: 120, ideal: 180)
            TableColumn("下载", value: \.download) {
                Text(bytes(Int64(clamping: $0.download)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 76, ideal: 90, max: 120)
            TableColumn("上传", value: \.upload) {
                Text(bytes(Int64(clamping: $0.upload)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 76, ideal: 90, max: 120)
        }
        .alternatingRowBackgrounds(.enabled)
        .contextMenu(forSelectionType: String.self) { ids in
            Button("关闭连接") {
                Task {
                    do { for id in ids { try await vpn.live.closeConnection(id: id) } }
                    catch { vpn.showToast(error.localizedDescription) }
                }
            }.disabled(vpn.status != .connected)
            Button("关闭全部连接") {
                Task {
                    do { try await vpn.live.closeAllConnections() }
                    catch { vpn.showToast(error.localizedDescription) }
                }
            }.disabled(vpn.status != .connected)
        } primaryAction: { ids in selection = ids.first }
    }

    private var requestsTable: some View {
        Table(requests, selection: $selection, sortOrder: $requestSort) {
            TableColumn("结束时间", value: \.closedAt) {
                Text($0.closedAt, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 76, ideal: 86, max: 110)
            TableColumn("目标", value: \.connection.destinationName)
            TableColumn("节点", value: \.connection.outboundName).width(min: 100, ideal: 140)
            TableColumn("规则", value: \.connection.ruleSummary).width(min: 110, ideal: 160)
            TableColumn("下载", value: \.connection.download) {
                Text(bytes(Int64(clamping: $0.connection.download)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 76, ideal: 88, max: 110)
            TableColumn("平均速率", value: \.averageRate) {
                Text(bytes(boundedRate($0.averageRate)) + "/s")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 84, ideal: 96, max: 120)
        }
        .alternatingRowBackgrounds(.enabled)
    }

    private var mitmTable: some View {
        Table(filteredTransactions, selection: $selectedTransactionID) {
            TableColumn("时间") { tx in
                Text(tx.timestamp, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(76)
            TableColumn("方法") { tx in
                Text(tx.method)
                    .font(.caption.weight(.semibold).monospaced())
            }
            .width(56)
            TableColumn("状态") { tx in
                Text(tx.statusCode.map(String.init) ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(tx.statusCode.map { (200..<300).contains($0) ? Color.green : Color.orange } ?? .secondary)
            }
            .width(54)
            TableColumn("URL") { tx in
                HStack(spacing: 6) {
                    MacPillBadge(text: "MITM", color: .purple)
                    Text(tx.url)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                }
            }
            TableColumn("改写 / 脚本") { tx in
                Text(tx.matchedScript ?? tx.matchedRewrite ?? "—")
                    .font(.caption)
                    .foregroundStyle(tx.isModified ? .orange : .secondary)
            }
            .width(min: 100, ideal: 150)
            TableColumn("耗时") { tx in
                Text("\(tx.durationMs) ms")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(72)
        }
        .alternatingRowBackgrounds(.enabled)
    }

    private var logsTable: some View {
        Table(logs, sortOrder: $logSort) {
            TableColumn("时间", value: \.date) {
                Text($0.date, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(84)
            TableColumn("级别", value: \.level.title) { entry in
                Text(entry.level.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(logLevelColor(entry.level))
            }
            .width(64)
            TableColumn("日志", value: \.payload) { entry in
                Text(entry.payload)
                    .font(.caption.monospaced())
            }
        }
        .alternatingRowBackgrounds(.enabled)
    }

    private var logFilters: some View {
        HStack(spacing: 12) {
            Picker("级别", selection: $level) {
                ForEach(NetworkPage.LevelFilter.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 160)

            Picker("标签", selection: $tag) {
                Text("全部标签").tag("")
                ForEach(Array(Set((pausedLogs ?? store.logs).compactMap(\.tag))).sorted(), id: \.self) { Text($0).tag($0) }
            }
            .frame(maxWidth: 180)

            Spacer(minLength: 8)

            Menu("内核日志级别") {
                ForEach(ClashLogEntry.Level.allCases, id: \.self) { item in
                    Button(item.title) {
                        changingLevel = true
                        Task {
                            defer { changingLevel = false }
                            var overrides = vpn.library.overrides ?? .empty
                            overrides.logLevel = item.rawValue
                            do { try await vpn.saveOverrides(overrides, profileID: nil) }
                            catch { vpn.showToast(error.localizedDescription) }
                        }
                    }
                }
            }
            .disabled(changingLevel || vpn.busy || vpn.switchingProfile)
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func logLevelColor(_ level: ClashLogEntry.Level) -> Color {
        switch level {
        case .error: .red
        case .warning: .orange
        case .info: .blue
        case .debug, .silent: .secondary
        }
    }

    private func togglePause() {
        if paused { pausedConnections = nil; pausedRequests = nil; pausedLogs = nil }
        else { pausedConnections = store.connections; pausedRequests = store.requests; pausedLogs = store.logs }
    }

    private func boundedRate(_ value: Double) -> Int64 {
        guard value.isFinite, value < Double(Int64.max) else { return Int64.max }
        return Int64(max(0, value))
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .binary)
    }
}
