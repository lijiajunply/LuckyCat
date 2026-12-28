import Foundation
import Observation

/// In-memory state for the network page: active connections, kernel logs and
/// live rates pushed by the tunnel's Clash core. Nothing here is persisted;
/// destinations are cleared when the app leaves memory.
@Observable
final class NetworkStore {
    enum Status: Equatable {
        case idle
        case waiting
        case streaming
    }

    static let maximumLogs = 2000

    private(set) var status: Status = .idle
    private(set) var connections: [ClashConnection] = []
    private(set) var logs: [ClashLogEntry] = []
    private(set) var downloadTotal: UInt64 = 0
    private(set) var uploadTotal: UInt64 = 0
    private(set) var downloadRate: Int64 = 0
    private(set) var uploadRate: Int64 = 0
    struct RateSample: Identifiable {
        let id = UUID()
        let date: Date
        let download: Int64
        let upload: Int64
    }

    private(set) var rateHistory: [RateSample] = []
    struct ClosedRequest: Identifiable {
        let connection: ClashConnection
        let closedAt: Date
        var inferredAfterReconnect = false
        var id: String { connection.id }
        var averageRate: Double {
            let duration = closedAt.timeIntervalSince(connection.start ?? closedAt)
            guard duration > 0 else { return 0 }
            return (Double(connection.upload) + Double(connection.download)) / duration
        }

        static func resolve(_ event: ClashConnectionEvent, previous: ClashConnection?,
                            current: ClashConnection?) -> ClosedRequest? {
            guard var connection = event.connection ?? previous ?? current else { return nil }
            // Close events may contain only final counters, while metadata
            // arrived in an earlier event or connection snapshot.
            connection.upload = max(connection.upload, previous?.upload ?? 0, current?.upload ?? 0, event.upload ?? 0)
            connection.download = max(connection.download, previous?.download ?? 0, current?.download ?? 0, event.download ?? 0)
            return ClosedRequest(connection: connection, closedAt: event.closedAt ?? .now)
        }

        static func missingAfterReset(_ batch: ClashConnectionEventBatch,
                                      previous: [String: ClashConnection], at date: Date) -> [ClosedRequest] {
            guard batch.reset else { return [] }
            let activeIDs = Set(batch.events.filter { $0.type == "new" }.map(\.id))
            return previous.filter { !activeIDs.contains($0.key) }.values.map {
                ClosedRequest(connection: $0, closedAt: date, inferredAfterReconnect: true)
            }
        }
    }

    private(set) var requests: [ClosedRequest] = []
    private var eventConnections: [String: ClashConnection] = [:]
    private(set) var memoryFootprint: UInt64?
    private(set) var lastUpdated: Date?
    private(set) var errorMessage: String?
    private(set) var isRunning = false
    private(set) var activeTrafficConsumers: Set<String> = []
    private(set) var isConnectionActive = false

    var hasTrafficConsumers: Bool {
        !activeTrafficConsumers.isEmpty
    }

    @ObservationIgnored private let live: ClashLiveClient
    @ObservationIgnored private var supervisor: Task<Void, Never>?
    /// At debug level a single request emits about a dozen lines, so they are
    /// appended in batches. The stream stays subscribed on every page because
    /// the core does not replay earlier lines to a late subscriber.
    @ObservationIgnored private var logUpdates: UpdateBatcher<ClashLogEntry>?

    init(live: ClashLiveClient) {
        self.live = live
        let logUpdates = UpdateBatcher<ClashLogEntry>(
            interval: .milliseconds(250), limit: Self.maximumLogs
        ) { [weak self] entries in
            self?.append(entries)
        }
        self.logUpdates = logUpdates
        live.configure(
            onLog: { logUpdates.append($0) },
            onConnections: { [weak self] snapshot in
                Task { @MainActor [weak self] in self?.apply(snapshot) }
            },
            onTraffic: { [weak self] rates in
                Task { @MainActor [weak self] in self?.apply(rates) }
            },
            onMemory: { [weak self] bytes in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.memoryFootprint = bytes
                }
            },
            onEvents: { [weak self] events in
                Task { @MainActor [weak self] in self?.apply(events) }
            },
            onDisconnect: { [weak self] message in
                Task { @MainActor [weak self] in self?.handleDisconnect(message) }
            }
        )
    }

    // MARK: - Consumer Lifecycle

    /// Reference-counted traffic/stream consumer registration. When at least one
    /// consumer is enabled and the tunnel connection is active, the live stream
    /// stays running; when no consumers remain or the connection drops, the
    /// stream stops immediately with zero polling.
    func setTrafficMonitorEnabled(owner: String, enabled: Bool) {
        if enabled {
            activeTrafficConsumers.insert(owner)
        } else {
            activeTrafficConsumers.remove(owner)
        }
        syncConsumers()
    }

    func setConnectionActive(_ active: Bool) {
        isConnectionActive = active
        syncConsumers()
    }

    private func syncConsumers() {
        if isConnectionActive && !activeTrafficConsumers.isEmpty {
            start()
        } else {
            stop()
        }
    }

    // MARK: - Lifecycle

    /// Starts following the tunnel's core. Idempotent; the supervisor keeps
    /// retrying until the tunnel's socket appears and closes the session when
    /// the tunnel goes away.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        rateHistory = []
        eventConnections = [:]
        memoryFootprint = nil
        downloadTotal = 0
        uploadTotal = 0
        lastUpdated = nil
        supervisor = Task { [weak self] in
            await self?.supervise()
        }
    }

    func stop() {
        guard isRunning else { return }
        logUpdates?.flush()
        isRunning = false
        supervisor?.cancel()
        supervisor = nil
        memoryFootprint = nil
        downloadRate = 0
        uploadRate = 0
        if status == .streaming || status == .waiting {
            status = .idle
        }
    }

    private func supervise() async {
        var holding = false
        defer { if holding { live.release() } }

        while !Task.isCancelled {
            if !holding {
                do {
                    try await live.acquire()
                    holding = true
                    if Task.isCancelled { return }
                    if status != .streaming { status = .streaming }
                    errorMessage = nil
                } catch {
                    if Task.isCancelled { return }
                    status = .waiting
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
            }

            if !live.isOpen {
                live.release()
                holding = false
                status = .waiting
                try? await Task.sleep(for: .seconds(1))
                continue
            }

            try? await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: - Actions

    func closeConnection(_ id: String) async {
        do {
            try await live.closeConnection(id: id)
            connections.removeAll { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func closeAllConnections() async {
        do {
            try await live.closeAllConnections()
            connections = []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearRequests() {
        requests.removeAll()
    }

    func clearLogs() {
        logUpdates?.discard()
        logs.removeAll()
    }

    func resetRateHistory() {
        rateHistory = []
        uploadRate = 0
        downloadRate = 0
    }

    func dismissError() {
        errorMessage = nil
    }

    // MARK: - Stream updates

    private func append(_ entries: [ClashLogEntry]) {
        guard isRunning else { return }
        // One assignment, so observers refresh once per batch.
        logs = (logs + entries).suffix(Self.maximumLogs)
    }

    private func apply(_ snapshot: ClashConnectionsSnapshot) {
        guard isRunning else { return }
        connections = snapshot.connections
        downloadTotal = snapshot.downloadTotal
        uploadTotal = snapshot.uploadTotal
        lastUpdated = .now
        if isRunning, status != .streaming { status = .streaming }
    }

    private func apply(_ batch: ClashConnectionEventBatch) {
        guard isRunning else { return }
        if batch.reset {
            // A reset contains all connections still open. Any previously
            // observed connection missing from it ended while the stream was
            // disconnected; the exact close time is unknown.
            for request in ClosedRequest.missingAfterReset(batch, previous: eventConnections, at: .now) {
                requests.removeAll { $0.id == request.id }
                requests.append(request)
            }
            if requests.count > 2000 { requests.removeFirst(requests.count - 2000) }
            eventConnections.removeAll()
        }
        for event in batch.events {
            switch event.type {
            case "new":
                if let connection = event.connection { eventConnections[event.id] = connection }
            case "update":
                guard var connection = eventConnections[event.id] else { continue }
                if let upload = event.upload { connection.upload = upload }
                if let download = event.download { connection.download = download }
                eventConnections[event.id] = connection
            case "closed":
                let previous = eventConnections.removeValue(forKey: event.id)
                guard let request = ClosedRequest.resolve(event, previous: previous,
                    current: connections.first(where: { $0.id == event.id })) else { continue }
                requests.removeAll { $0.id == event.id }
                requests.append(request)
                if requests.count > 2000 { requests.removeFirst(requests.count - 2000) }
            default:
                break
            }
        }
    }

    private func apply(_ rates: ClashTrafficRates) {
        guard isRunning else { return }
        rateHistory.append(RateSample(date: .now, download: max(0, rates.download), upload: max(0, rates.upload)))
        if rateHistory.count > 60 { rateHistory.removeFirst(rateHistory.count - 60) }
        uploadRate = rates.upload
        downloadRate = rates.download
        if isRunning, status != .streaming { status = .streaming }
    }

    private func handleDisconnect(_ message: String?) {
        if isRunning {
            status = .waiting
        }
        if let message, !message.isEmpty {
            errorMessage = message
        }
    }
}

#if DEBUG
extension NetworkStore {
    /// Seeds the page for SwiftUI previews without opening a socket.
    func seed(
        status: Status = .streaming,
        connections: [ClashConnection] = PreviewSamples.connections,
        logs: [ClashLogEntry] = PreviewSamples.logs,
        downloadTotal: UInt64 = 86_000_000,
        uploadTotal: UInt64 = 12_000_000,
        downloadRate: Int64 = 240_000,
        uploadRate: Int64 = 32_000
    ) {
        self.status = status
        self.connections = connections
        self.logs = logs
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        let now = Date.now
        rateHistory = (0..<60).map { index in
            let pulse = index % 17 < 5 ? Double(index % 5 + 1) / 5 : 0.02
            return RateSample(date: now.addingTimeInterval(Double(index - 59)),
                              download: Int64(Double(max(0, downloadRate)) * pulse),
                              upload: Int64(Double(max(0, uploadRate)) * pulse))
        }
        lastUpdated = .now
    }
}
#endif
