import Clash
import Foundation

/// Bridges the Go `Clash.xcframework` MitM interceptor callbacks to Swift's
/// `MitMJSScriptExecutor`, bounded transaction/pinning/log queues, and Keychain
/// Root CA loading. Shared by `LuckyClashPacketTunnel`, `LuckyClashMacTunnel`,
/// and `LuckyClashMac`'s in-process local engine.
nonisolated final class MitMCoreCoordinator: NSObject, ClashMitMCallbackProtocol, @unchecked Sendable {
    static let shared = MitMCoreCoordinator()

    private static let maxQueuedTransactions = 100
    private static let maxQueuedPinningEvents = 64
    private static let maxQueuedScriptLogs = 200

    private let lock = NSLock()
    private let executor: MitMJSScriptExecutor
    private var queuedTransactions: [MitMTunnelTransaction] = []
    private var queuedPinningEvents: [MitMPinningEvent] = []
    private var queuedScriptLogs: [MitMScriptLogEvent] = []

    /// Optional direct push handlers used when running in-process (macOS local mode).
    var onDirectTransaction: (@Sendable (MitMTunnelTransaction) -> Void)?
    var onDirectPinningEvent: (@Sendable (MitMPinningEvent) -> Void)?
    var onDirectScriptLog: (@Sendable (MitMScriptLogEvent) -> Void)?

    override init() {
        self.executor = MitMJSScriptExecutor()
        super.init()
        self.executor.logSink = { [weak self] event in
            self?.recordScriptLog(event)
        }
    }

    /// Reads the latest compiled MitM snapshot from the shared App Group container
    /// and the device-only Root CA PEM pair from Keychain, then applies them
    /// atomically to the running Go Clash core without restarting VPN.
    @discardableResult
    func applyCurrentSnapshot() -> (applied: Bool, message: String?) {
        guard let snapshot = MitMTunnelStore.loadSnapshot(), snapshot.enabled else {
            ClashClearMitM()
            ClashSetMitMCallback(nil)
            return (true, nil)
        }

        guard let caPair = MitMKeychainSchema.loadRootCAPEMPair() else {
            ClashClearMitM()
            ClashSetMitMCallback(nil)
            return (false, "未找到本机 Root CA 证书或私钥，MitM 未激活。")
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let jsonData = try? encoder.encode(snapshot),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return (false, "无法序列化 MitM 规则快照。")
        }

        ClashSetMitMCallback(self)
        var error: NSError?
        let ok = ClashConfigureMitM(jsonString, caPair.certPEM, caPair.keyPEM, &error)
        if !ok {
            ClashClearMitM()
            return (false, error?.localizedDescription ?? "Go MitM 内核配置失败。")
        }
        return (true, nil)
    }

    func clear() {
        ClashClearMitM()
        ClashSetMitMCallback(nil)
        lock.withLock {
            queuedTransactions.removeAll()
            queuedPinningEvents.removeAll()
            queuedScriptLogs.removeAll()
        }
    }

    func handleMemoryPressure() {
        ClashClearMitMCertCache()
        lock.withLock {
            queuedTransactions.removeAll()
            queuedScriptLogs.removeAll()
        }
    }

    func drainEvents() -> (
        transactions: [MitMTunnelTransaction],
        pinningEvents: [MitMPinningEvent],
        scriptLogs: [MitMScriptLogEvent]
    ) {
        lock.withLock {
            let txs = queuedTransactions
            let pins = queuedPinningEvents
            let logs = queuedScriptLogs
            queuedTransactions.removeAll(keepingCapacity: false)
            queuedPinningEvents.removeAll(keepingCapacity: false)
            queuedScriptLogs.removeAll(keepingCapacity: false)
            return (txs, pins, logs)
        }
    }

    // MARK: - ClashMitMCallbackProtocol

    func evaluateScript(_ payloadJSON: String?) -> String {
        guard let payloadJSON, !payloadJSON.isEmpty else {
            return "{}"
        }
        return executor.evaluateJSON(payloadJSON)
    }

    func onPinningAlert(_ host: String?, reason: String?) {
        guard let host, !host.isEmpty else { return }
        let event = MitMPinningEvent(
            host: host,
            reason: reason ?? "bad_certificate",
            timestamp: Date()
        )
        if let direct = onDirectPinningEvent {
            direct(event)
            return
        }
        lock.withLock {
            queuedPinningEvents.append(event)
            if queuedPinningEvents.count > Self.maxQueuedPinningEvents {
                queuedPinningEvents.removeFirst(queuedPinningEvents.count - Self.maxQueuedPinningEvents)
            }
        }
    }

    func onTransaction(_ transactionJSON: String?) {
        guard let transactionJSON, let data = transactionJSON.data(using: .utf8) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let transaction = try? decoder.decode(MitMTunnelTransaction.self, from: data) else {
            return
        }
        if let direct = onDirectTransaction {
            direct(transaction)
            return
        }
        lock.withLock {
            queuedTransactions.append(transaction)
            if queuedTransactions.count > Self.maxQueuedTransactions {
                queuedTransactions.removeFirst(queuedTransactions.count - Self.maxQueuedTransactions)
            }
        }
    }

    private func recordScriptLog(_ event: MitMScriptLogEvent) {
        if let direct = onDirectScriptLog {
            direct(event)
            return
        }
        lock.withLock {
            queuedScriptLogs.append(event)
            if queuedScriptLogs.count > Self.maxQueuedScriptLogs {
                queuedScriptLogs.removeFirst(queuedScriptLogs.count - Self.maxQueuedScriptLogs)
            }
        }
    }
}
