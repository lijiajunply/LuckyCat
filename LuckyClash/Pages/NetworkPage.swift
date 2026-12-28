import SwiftUI

/// Live view of what the tunnel's Clash core is doing: the connections it is
/// carrying and the log lines it emits. Data comes from the core's control
/// socket, so it is only available while the tunnel is running.
struct NetworkPage: View {
    enum Feed: String, CaseIterable, Identifiable {
        case connections
        case requests
        case mitm
        case logs

        var id: String { rawValue }

        var title: String {
            switch self {
            case .connections: "连接"
            case .requests: "请求"
            case .mitm: "抓包"
            case .logs: "日志"
            }
        }
    }

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all
        case info
        case warning
        case error
        case debug

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: "全部级别"
            case .info: "信息"
            case .warning: "警告"
            case .error: "错误"
            case .debug: "调试"
            }
        }

        func matches(_ level: ClashLogEntry.Level) -> Bool {
            switch self {
            case .all: true
            case .info: level == .info
            case .warning: level == .warning
            case .error: level == .error
            case .debug: level == .debug
            }
        }
    }

    let vpn: PrototypeVPN

    @State private var feed: Feed
    @State private var search = ""
    @State private var level: LevelFilter = .all
    @State private var logTag = ""
    @State private var pausedLogs: [ClashLogEntry]?
    @State private var changingLogLevel = false
    @State private var selectedConnection: ClashConnection?
    @State private var selectedTransaction: HTTPTransactionRecord?
    @State private var showingClear = false
    @State private var showingClearRequests = false
    @State private var pausedRequests: [NetworkStore.ClosedRequest]?
    @State private var requestSort: RequestSort = .time

    enum RequestSort: String, CaseIterable {
        case time = "时间"
        case traffic = "流量"
        case rate = "平均速率"
    }

    init(vpn: PrototypeVPN, initialFeed: Feed = .connections) {
        self.vpn = vpn
        _feed = State(initialValue: initialFeed)
    }

    private var store: NetworkStore { vpn.network }

    var body: some View {
        NavigationStack {
            List {
                feedSection
                switch feed {
                case .connections: connectionsContent
                case .requests: requestsContent
                case .mitm: mitmTransactionsContent
                case .logs: logsContent
                }
                statusSection
            }
            .navigationTitle("网络日志")
            .toast(vpn.toast)
            .searchable(
                text: $search,
                placement: .automatic,
                prompt: searchPrompt
            )
            .toolbar { toolbarContent }
            .sheet(item: $selectedConnection) { connection in
                ConnectionDetailView(connection: connection, vpn: vpn)
            }
            .sheet(item: $selectedTransaction) { transaction in
                HTTPTransactionDetailView(transaction: transaction, scriptLogs: vpn.mitm.scriptLogs)
            }
            .alert("清除日志？", isPresented: $showingClear) {
                Button("取消", role: .cancel) {}
                Button("清除", role: .destructive) {
                    store.clearLogs()
                    if pausedLogs != nil { pausedLogs = [] }
                }
            } message: {
                Text("将清空当前显示的日志，不影响 VPN 连接。")
            }
            .alert("清除请求历史？", isPresented: $showingClearRequests) {
                Button("取消", role: .cancel) {}
                Button("清除", role: .destructive) {
                    store.clearRequests()
                    if pausedRequests != nil { pausedRequests = [] }
                }
            }
            .alert("内核操作失败", isPresented: errorBinding) {
                Button("好") { store.dismissError() }
            } message: {
                Text(store.errorMessage ?? "")
            }
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusTitle)
                Spacer()
                if let updated = store.lastUpdated, store.status == .streaming {
                    Text(updated, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if store.status == .streaming {
                LabeledContent("会话流量", value: "↓ \(bytes(store.downloadTotal)) · ↑ \(bytes(store.uploadTotal))")
                LabeledContent("实时速率", value: "↓ \(rate(store.downloadRate))/s · ↑ \(rate(store.uploadRate))/s")
            }
        } footer: {
            Text(statusHint)
        }
    }

    private var statusColor: Color {
        switch store.status {
        case .streaming: .green
        case .waiting: .orange
        case .idle: Color.secondary
        }
    }

    private var statusTitle: String {
        switch store.status {
        case .streaming: "实时监听内核"
        case .waiting: "等待内核"
        case .idle: store.connections.isEmpty && store.logs.isEmpty ? "未连接" : "显示上次会话"
        }
    }

    private var statusHint: String {
        switch store.status {
        case .streaming:
            "连接列表每秒刷新，日志在到达时追加。可通过滑动关闭单条连接。"
        case .waiting:
            vpn.isActive
                ? "已连接 VPN，但内核控制通道暂未就绪。若持续显示，请尝试重新连接。"
                : "正在等待 VPN 内核启动。连接 VPN 后会自动接入，无需刷新。"
        case .idle:
            "连接 VPN 后可查看实时连接与内核日志。"
        }
    }

    // MARK: - Feed picker

    private var feedSection: some View {
        Section {
            Picker("视图", selection: $feed) {
                ForEach(Feed.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("network-feed")
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Connections

    private var filteredConnections: [ClashConnection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.connections }
        return store.connections.filter { connection in
            [
                connection.destinationName,
                connection.metadata.host,
                connection.metadata.sniffHost,
                connection.metadata.destinationIP,
                connection.rule,
                connection.rulePayload,
                connection.chains.joined(separator: " "),
            ]
            .joined(separator: " ")
            .lowercased()
            .contains(query)
        }
    }

    @ViewBuilder private var connectionsContent: some View {
        let connections = filteredConnections
        if connections.isEmpty {
            Section {
                ContentUnavailableView(
                    search.isEmpty ? "暂无活动连接" : "没有匹配的连接",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text(emptyConnectionsHint)
                )
            }
        } else {
            Section {
                ForEach(connections) { connection in
                    connectionRow(connection)
                }
            } header: {
                HStack {
                    Text("活动连接 \(connections.count)")
                    Spacer()
                    Text("↓ \(bytes(store.downloadTotal)) · ↑ \(bytes(store.uploadTotal))")
                        .font(.caption.monospacedDigit())
                }
            }
        }
    }

    private var emptyConnectionsHint: String {
        switch store.status {
        case .streaming: "当前没有经过内核的连接。打开网页或应用后会自动出现。"
        case .waiting: "内核启动后，连接会自动出现在这里。"
        case .idle: "连接 VPN 后，内核处理的连接会显示在这里。"
        }
    }

    private func connectionRow(_ connection: ClashConnection) -> some View {
        Button {
            selectedConnection = connection
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: connection.isRejected
                    ? "nosign"
                    : (connection.isDirect ? "arrow.right.circle" : "arrow.triangle.branch"))
                    .foregroundStyle(
                        connection.isRejected
                            ? Color.red
                            : (connection.isDirect ? Color.secondary : Color.accentColor)
                    )
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(connection.destinationWithPort)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isMitMDecryptedHost(connection.destinationName) {
                            Text("MITM")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(.purple)
                        }
                    }
                    Text(connectionSubtitle(connection))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("↓ \(bytes(connection.download))")
                        .font(.caption.monospacedDigit())
                    Text("↑ \(bytes(connection.upload))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connection-\(connection.id)")
        .swipeActions(edge: .trailing) {
            if store.status == .streaming {
                Button(role: .destructive) {
                    Task { await store.closeConnection(connection.id) }
                } label: {
                    Label("关闭", systemImage: "xmark.circle")
                }
            }
        }
    }

    private func connectionSubtitle(_ connection: ClashConnection) -> String {
        var parts: [String] = []
        if !connection.metadata.network.isEmpty {
            parts.append(connection.metadata.network.uppercased())
        }
        if !connection.ruleSummary.isEmpty {
            parts.append(connection.ruleSummary)
        }
        if !connection.chains.isEmpty {
            parts.append(connection.outboundName)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Closed requests

    private var filteredRequests: [NetworkStore.ClosedRequest] {
        Self.filter(pausedRequests ?? store.requests, search: search, sort: requestSort)
    }

    private static func filter(
        _ requests: [NetworkStore.ClosedRequest], search: String, sort: RequestSort
    ) -> [NetworkStore.ClosedRequest] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = requests.filter {
            query.isEmpty || $0.connection.destinationName.localizedStandardContains(query)
                || $0.connection.ruleSummary.localizedStandardContains(query)
                || $0.connection.chains.joined(separator: " ").localizedStandardContains(query)
        }
        switch sort {
        case .time: return entries.sorted { $0.closedAt > $1.closedAt }
        case .traffic:
            return entries.sorted {
                Double($0.connection.download) + Double($0.connection.upload)
                    > Double($1.connection.download) + Double($1.connection.upload)
            }
        case .rate: return entries.sorted { $0.averageRate > $1.averageRate }
        }
    }

    @ViewBuilder private var requestsContent: some View {
        let requests = filteredRequests
        Section("已关闭请求 \(requests.count)") {
            if requests.isEmpty {
                Text("暂无请求历史").foregroundStyle(.secondary)
            }
            ForEach(requests) { request in
                Button { selectedConnection = request.connection } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(request.connection.destinationWithPort).lineLimit(1)
                            if isMitMDecryptedHost(request.connection.destinationName) {
                                Text("MITM")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(.purple)
                            }
                            Spacer()
                            Text(request.closedAt, format: .dateTime.hour().minute().second())
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text("\(connectionSubtitle(request.connection)) · ↓ \(bytes(request.connection.download)) · ↑ \(bytes(request.connection.upload))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if request.inferredAfterReconnect {
                            Text("重连时发现结束，时间和流量可能不完整")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var requestsExport: NetworkExport {
        let requests = pausedRequests ?? store.requests, search = search, sort = requestSort
        return NetworkExport { Self.exportText(Self.filter(requests, search: search, sort: sort)) }
    }

    private static func exportText(_ requests: [NetworkStore.ClosedRequest]) -> String {
        requests.map { request in
            let connection = request.connection
            return [
                request.closedAt.formatted(.iso8601),
                connection.destinationWithPort,
                connection.ruleSummary,
                connection.chains.joined(separator: " → "),
                request.inferredAfterReconnect ? "重连时发现结束（时间和流量可能不完整）" : "",
                "↓ \(ImportSummary.bytes(connection.download)) ↑ \(ImportSummary.bytes(connection.upload))"
            ].joined(separator: "  ")
        }.joined(separator: "\n")
    }

    // MARK: - MitM HTTP Capture

    private func isMitMDecryptedHost(_ host: String) -> Bool {
        guard vpn.mitm.configuration.enabled else { return false }
        let normalized = PinningGuard.normalizeHost(host)
        return vpn.mitm.transactions.contains { PinningGuard.normalizeHost($0.host) == normalized }
    }

    private var filteredTransactions: [HTTPTransactionRecord] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return vpn.mitm.transactions }
        return vpn.mitm.transactions.filter { tx in
            tx.url.lowercased().contains(query)
                || tx.host.lowercased().contains(query)
                || tx.method.lowercased().contains(query)
                || (tx.matchedRewrite?.lowercased().contains(query) ?? false)
                || (tx.matchedScript?.lowercased().contains(query) ?? false)
        }
    }

    @ViewBuilder private var mitmTransactionsContent: some View {
        let items = filteredTransactions
        if items.isEmpty {
            Section {
                ContentUnavailableView(
                    vpn.mitm.configuration.enabled && vpn.mitm.configuration.captureTraffic
                        ? "暂无 HTTP 抓包记录"
                        : "未开启 HTTP 抓包",
                    systemImage: "lock.open.display",
                    description: Text(
                        vpn.mitm.configuration.enabled && vpn.mitm.configuration.captureTraffic
                            ? "命中 MitM 域名白名单的 HTTPS 请求将显示在这里，点击可查看脱敏后的明文头与 Body。"
                            : "请先在「设置 → MitM 与脚本模块」开启 MitM 解密引擎与 HTTP 抓包记录。"
                    )
                )
            }
        } else {
            Section("HTTP 抓包记录 \(items.count)") {
                ForEach(items) { tx in
                    Button {
                        selectedTransaction = tx
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("MITM")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(.purple)
                                Text(tx.method)
                                    .font(.caption.weight(.semibold).monospaced())
                                if let status = tx.statusCode {
                                    Text("\(status)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle((200..<300).contains(status) ? .green : .orange)
                                }
                                Spacer()
                                Text("\(tx.durationMs) ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(tx.url)
                                .font(.caption.monospaced())
                                .lineLimit(2)
                                .truncationMode(.middle)
                            if let tag = tx.matchedScript ?? tx.matchedRewrite {
                                Text("已改写：\(tag)")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Logs

    private var filteredLogs: [ClashLogEntry] {
        Self.filter(pausedLogs ?? store.logs, search: search, level: level, tag: logTag)
    }

    private static func filter(
        _ logs: [ClashLogEntry], search: String, level: LevelFilter, tag: String
    ) -> [ClashLogEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return logs.filter { entry in
            guard level.matches(entry.level), tag.isEmpty || entry.tag == tag else { return false }
            guard !query.isEmpty else { return true }
            return entry.payload.lowercased().contains(query)
                || (entry.tag?.lowercased().contains(query) ?? false)
        }
    }

    @ViewBuilder private var logsContent: some View {
        let logs = filteredLogs
        if logs.isEmpty {
            Section {
                ContentUnavailableView(
                    search.isEmpty && level == .all ? "暂无日志" : "没有匹配的日志",
                    systemImage: "text.alignleft",
                    description: Text("内核日志会在运行时追加到这里。")
                )
            }
        } else {
            Section {
                ForEach(logs.reversed()) { entry in
                    logRow(entry)
                }
            } header: {
                HStack {
                    Text("日志 \(logs.count)")
                    Spacer()
                    Text(pausedLogs == nil ? "最新在上" : "已暂停")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func logRow(_ entry: ClashLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(entry.level.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(levelColor(entry.level))
                if let tag = entry.tag {
                    Text(tag)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            Text(entry.payload)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(8)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("log-\(entry.id.uuidString)")
    }

    private func levelColor(_ level: ClashLogEntry.Level) -> Color {
        switch level {
        case .warning: .orange
        case .error: .red
        case .info, .debug, .silent: .secondary
        }
    }

    private var logsExport: NetworkExport {
        let logs = pausedLogs ?? store.logs, search = search, level = level, tag = logTag
        return NetworkExport { Self.exportText(Self.filter(logs, search: search, level: level, tag: tag)) }
    }

    private static func exportText(_ logs: [ClashLogEntry]) -> String {
        logs.map { entry in
            let time = entry.date.formatted(date: .omitted, time: .standard)
            return "\(time) [\(entry.level.title)] \(entry.payload)"
        }
        .joined(separator: "\n")
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        switch feed {
        case .connections:
            ToolbarItem(placement: .platformTrailing) {
                Button {
                    Task { await store.closeAllConnections() }
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .accessibilityLabel("关闭全部连接")
                .disabled(store.connections.isEmpty || store.status != .streaming)
            }
        case .requests:
            ToolbarItem(placement: .platformTrailing) {
                Menu {
                    Picker("排序", selection: $requestSort) {
                        ForEach(RequestSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button(pausedRequests == nil ? "暂停刷新" : "恢复刷新") {
                        if pausedRequests == nil { pausedRequests = store.requests }
                        else { pausedRequests = nil }
                    }
                    ShareLink(item: requestsExport, preview: SharePreview("LuckyClash 请求历史")) {
                        Label("导出请求", systemImage: "square.and.arrow.up")
                    }.disabled(filteredRequests.isEmpty)
                    Button("清除请求", systemImage: "trash", role: .destructive) {
                        showingClearRequests = true
                    }.disabled(store.requests.isEmpty && (pausedRequests?.isEmpty ?? true))
                } label: {
                    Image(systemName: pausedRequests == nil ? "ellipsis.circle" : "pause.circle")
                }.accessibilityLabel("请求历史操作")
            }
        case .mitm:
            ToolbarItem(placement: .platformTrailing) {
                Button(role: .destructive) {
                    vpn.mitm.clearTransactions()
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("清除抓包记录")
                .disabled(vpn.mitm.transactions.isEmpty)
            }
        case .logs:
            ToolbarItem(placement: .platformTrailing) {
                Menu {
                    Menu("内核日志级别") {
                        ForEach(ClashLogEntry.Level.allCases, id: \.self) { item in
                            Button {
                                setCoreLogLevel(item)
                            } label: {
                                if vpn.library.overrides?.logLevel == item.rawValue {
                                    Label(item.title, systemImage: "checkmark")
                                } else {
                                    Text(item.title)
                                }
                            }
                        }
                    }.disabled(changingLogLevel || vpn.busy || vpn.switchingProfile)
                    Button(pausedLogs == nil ? "暂停刷新" : "恢复刷新") {
                        if pausedLogs == nil { pausedLogs = store.logs }
                        else { pausedLogs = nil }
                    }
                    Picker("标签", selection: $logTag) {
                        Text("全部标签").tag("")
                        ForEach(Array(Set((pausedLogs ?? store.logs).compactMap(\.tag))).sorted(), id: \.self) { tag in
                            Text(tag).tag(tag)
                        }
                    }
                    Picker("级别", selection: $level) {
                        ForEach(LevelFilter.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    ShareLink(item: logsExport, preview: SharePreview("LuckyClash 日志")) {
                        Label("导出日志", systemImage: "square.and.arrow.up")
                    }
                    .disabled(filteredLogs.isEmpty)
                    Button(role: .destructive) {
                        showingClear = true
                    } label: {
                        Label("清除日志", systemImage: "trash")
                    }
                    .disabled(store.logs.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("日志操作")
            }
        }
    }

    private func setCoreLogLevel(_ level: ClashLogEntry.Level) {
        changingLogLevel = true
        Task {
            defer { changingLogLevel = false }
            var overrides = vpn.library.overrides ?? .empty
            overrides.logLevel = level.rawValue
            do {
                try await vpn.saveOverrides(overrides, profileID: nil)
            } catch {
                vpn.showToast(error.localizedDescription)
            }
        }
    }

    // MARK: - Footer

    private var privacySection: some View {
        Section {
            Text("连接与日志只保存在本机内存，不会写入诊断或上传；退出 App 后清空。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Formatting

    private var searchPrompt: String {
        feed == .logs ? "搜索日志" : "搜索域名、规则或节点"
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.dismissError() } }
        )
    }

    private func bytes(_ count: UInt64) -> String {
        ImportSummary.bytes(count)
    }

    private func rate(_ value: Int64) -> String {
        ImportSummary.bytes(UInt64(max(0, value)))
    }
}

#if DEBUG
#Preview("网络 · 连接") {
    NetworkPage(vpn: .previewNetwork())
}

#Preview("网络 · 日志") {
    NetworkPage(vpn: .previewNetwork(), initialFeed: .logs)
}

#Preview("网络 · 未连接") {
    NetworkPage(vpn: .previewNetwork(status: .idle))
}
#endif
