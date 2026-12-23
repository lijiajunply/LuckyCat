import NetworkExtension
import SwiftUI

struct MacNetworkView: View {
    let vpn: PrototypeVPN
    @State private var feed = NetworkPage.Feed.connections
    @State private var search = ""
    @State private var selection: String?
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
    /// Enough to enable the button without filtering, sorting and formatting.
    private var hasExport: Bool {
        switch feed {
        case .connections: !(pausedConnections ?? store.connections).isEmpty
        case .requests: !(pausedRequests ?? store.requests).isEmpty
        case .logs: !(pausedLogs ?? store.logs).isEmpty
        }
    }
    private func exportText() -> String {
        if feed == .logs { return logs.map { "\($0.date.ISO8601Format()) [\($0.level.title)] \($0.payload)" }.joined(separator: "\n") }
        let values = feed == .connections ? connections : requests.map(\.connection)
        return values.map { "\($0.destinationWithPort)\t\($0.outboundName)\t\($0.ruleSummary)\t↓\($0.download)\t↑\($0.upload)" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("显示", selection: $feed) {
                ForEach(NetworkPage.Feed.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 420)
            .padding(20)
            if feed == .logs { logFilters }
            switch feed {
            case .connections: connectionsTable
            case .requests: requestsTable
            case .logs: logsTable
            }
            HStack {
                Text(vpn.status == .connected ? "↓ \(bytes(store.downloadRate))/s · ↑ \(bytes(store.uploadRate))/s" : "VPN 已断开")
                if let memory = store.memoryFootprint { Text("内存 \(bytes(Int64(clamping: memory)))") }
                Spacer()
                Button(paused ? "继续显示" : "暂停显示") { togglePause() }
            }
            .font(.platformCallout)
            .monospacedDigit()
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Text("连接、请求与日志仅保存在内存中。导出内容可能包含访问目标，请谨慎分享。")
                .font(.platformCaption).foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
        }
        .font(.platformBody)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("网络")
        .searchable(text: $search, prompt: "搜索目标、节点、规则或日志")
        .toolbar {
            ShareLink(item: NetworkExport { exportText() }, preview: SharePreview("LuckyClash \(feed.title)")) {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .disabled(!hasExport)
            if feed != .connections {
                Button("清除", systemImage: "trash", role: .destructive) { showingClear = true }
            }
        }
        .alert("清除当前历史？", isPresented: $showingClear) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                if feed == .logs { store.clearLogs(); if paused { pausedLogs = [] } }
                else { store.clearRequests(); if paused { pausedRequests = [] } }
            }
        }
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let detail {
                ConnectionDetailView(connection: detail, vpn: vpn)
                    .inspectorColumnWidth(min: 280, ideal: 320, max: 420)
            }
        }
        .onChange(of: feed) { selection = nil }
    }

    private var connectionsTable: some View {
        Table(connections, selection: $selection, sortOrder: $connectionSort) {
            TableColumn("目标", value: \.destinationName)
            TableColumn("节点", value: \.outboundName)
            TableColumn("规则", value: \.ruleSummary)
            TableColumn("下载", value: \.download) { Text(bytes(Int64(clamping: $0.download))) }
            TableColumn("上传", value: \.upload) { Text(bytes(Int64(clamping: $0.upload))) }
        }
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
            TableColumn("结束时间", value: \.closedAt) { Text($0.closedAt, format: .dateTime.hour().minute().second()) }
            TableColumn("目标", value: \.connection.destinationName)
            TableColumn("节点", value: \.connection.outboundName)
            TableColumn("规则", value: \.connection.ruleSummary)
            TableColumn("下载", value: \.connection.download) { Text(bytes(Int64(clamping: $0.connection.download))) }
            TableColumn("平均速率", value: \.averageRate) { Text(bytes(boundedRate($0.averageRate)) + "/s") }
        }
    }
    private var logsTable: some View {
        Table(logs, sortOrder: $logSort) {
            TableColumn("时间", value: \.date) { Text($0.date, format: .dateTime.hour().minute().second()) }.width(90)
            TableColumn("级别", value: \.level.title).width(70)
            TableColumn("日志", value: \.payload)
        }
    }
    private var logFilters: some View {
        HStack {
            Picker("级别", selection: $level) {
                ForEach(NetworkPage.LevelFilter.allCases) { Text($0.title).tag($0) }
            }
            Picker("标签", selection: $tag) {
                Text("全部标签").tag("")
                ForEach(Array(Set((pausedLogs ?? store.logs).compactMap(\.tag))).sorted(), id: \.self) { Text($0).tag($0) }
            }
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
            }.disabled(changingLevel || vpn.busy || vpn.switchingProfile)
        }.padding(.horizontal).padding(.bottom, 8)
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
