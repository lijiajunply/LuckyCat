import Clash
import Darwin
import Foundation
import Network

/// Runs the Clash core inside the macOS app process when TUN mode is off
/// (e.g., System Proxy only or local mixed-port only), so users don't need
/// a NetworkExtension System Extension just to use System Proxy.
nonisolated final class MacLocalClashEngine: @unchecked Sendable {
    enum Failure: LocalizedError {
        case configuration(String)
        case core(String)
        case unavailable

        var errorDescription: String? {
            switch self {
            case .configuration(let message): message
            case .core(let message): message
            case .unavailable: "本地代理内核尚未就绪，请稍后重试。"
            }
        }
    }

    static let shared = MacLocalClashEngine()

    private let lifecycle = DispatchQueue(label: "com.luckyfish.LuckyClash.local.lifecycle")
    private let stateLock = NSLock()
    private var service: ClashBoxService?
    private var platform: LocalPlatform?
    private var socketPathValue: String?
    private var runningProfileIDValue: UUID?
    private var activePortValue: Int?

    var isRunning: Bool {
        stateLock.withLock { service != nil }
    }

    var activeSocketPath: String? {
        stateLock.withLock { socketPathValue }
    }

    var runningProfileID: UUID? {
        stateLock.withLock { runningProfileIDValue }
    }

    var activePort: Int? {
        stateLock.withLock { activePortValue }
    }

    func start(
        configurationText: String,
        profileID: UUID,
        groupSelections: [String: String],
        selectedNode: String?,
        mode: TrafficMode?,
        port: Int
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lifecycle.async { [self] in
                do {
                    stopLocked()
                    let runtime = try ClashLatencyTester.prepareSharedEngine()
                    let resources = try PlatformEnvironment.sharedContainer()
                        .appending(path: "working", directoryHint: .isDirectory)
                    try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
                    let prepared = try MacConfigurationPolicy.prepare(
                        configurationText,
                        resources: resources,
                        runtime: runtime,
                        localProxyPort: port
                    )

                    let platform = LocalPlatform()
                    platform.startPathMonitor()
                    var error: NSError?
                    guard let service = ClashNewService(platform, &error) else {
                        platform.stop()
                        throw error ?? Failure.core("无法创建本地 Clash 内核。")
                    }

                    let outcome = service.startClassified(prepared)
                    let errorClass = outcome?.errorClass ?? "unknown"
                    if !errorClass.isEmpty, errorClass != ClashCoreOutcomeCommitted {
                        try? service.close()
                        platform.stop()
                        throw Failure.core(outcome?.message ?? "本地 Clash 内核拒绝配置。")
                    }

                    let socketPath = ClashAPIPath()
                    guard !socketPath.isEmpty, waitForSocket(socketPath) else {
                        try? service.close()
                        platform.stop()
                        throw Failure.core("本地控制通道未就绪（\(socketPath)）。")
                    }

                    do {
                        try applySelection(
                            socketPath: socketPath,
                            groupSelections: groupSelections,
                            globalNode: selectedNode,
                            mode: mode
                        )
                    } catch {
                        try? service.close()
                        platform.stop()
                        throw error
                    }

                    stateLock.withLock {
                        self.service = service
                        self.platform = platform
                        self.socketPathValue = socketPath
                        self.runningProfileIDValue = profileID
                        self.activePortValue = port
                    }
                    _ = MitMCoreCoordinator.shared.applyCurrentSnapshot()
                    continuation.resume()
                } catch {
                    stopLocked()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func reload(
        configurationText: String,
        selection: TunnelReloadMessage.Selection,
        port: Int
    ) async -> TunnelReloadMessage.Reply {
        await withCheckedContinuation { continuation in
            lifecycle.async { [self] in
                func finish(_ outcome: TunnelReloadMessage.Outcome, _ message: String? = nil) {
                    continuation.resume(
                        returning: .init(
                            version: TunnelReloadMessage.version,
                            id: UUID(),
                            outcome: outcome,
                            message: message
                        )
                    )
                }
                guard let service = stateLock.withLock({ self.service }),
                      let socketPath = stateLock.withLock({ self.socketPathValue }) else {
                    finish(.restart)
                    return
                }
                if selection.mode == .global, (selection.node ?? "").isEmpty {
                    finish(.rejected, "全局模式需要选择一个代理节点。")
                    return
                }
                do {
                    let runtime = try ClashLatencyTester.prepareSharedEngine()
                    let resources = try PlatformEnvironment.sharedContainer()
                        .appending(path: "working", directoryHint: .isDirectory)
                    try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
                    let prepared = try MacConfigurationPolicy.prepare(
                        configurationText,
                        resources: resources,
                        runtime: runtime,
                        localProxyPort: port
                    )
                    let result = service.reloadClassified(prepared)
                    switch result?.errorClass {
                    case "", ClashCoreOutcomeCommitted:
                        try applySelection(
                            socketPath: socketPath,
                            groupSelections: selection.groupSelections,
                            globalNode: selection.node,
                            mode: selection.mode
                        )
                        stateLock.withLock {
                            self.runningProfileIDValue = selection.profileID
                            self.activePortValue = port
                        }
                        _ = MitMCoreCoordinator.shared.applyCurrentSnapshot()
                        finish(.applied)
                    case ClashCoreOutcomeConfig:
                        finish(.rejected, "内核拒绝新配置，当前连接继续使用原配置。")
                    default:
                        finish(.restart)
                    }
                } catch {
                    finish(.restart)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lifecycle.async { [self] in
                stopLocked()
                continuation.resume()
            }
        }
    }

    func freeMemory() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lifecycle.async {
                MitMCoreCoordinator.shared.handleMemoryPressure()
                ClashFreeMemory()
                continuation.resume()
            }
        }
    }

    func reloadMitMSnapshot() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lifecycle.async { [self] in
                if stateLock.withLock({ self.service != nil }) {
                    _ = MitMCoreCoordinator.shared.applyCurrentSnapshot()
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Internals

    private func stopLocked() {
        MitMCoreCoordinator.shared.clear()
        let (currentService, currentPlatform, currentSocket) = stateLock.withLock {
            let s = self.service
            let p = self.platform
            let sock = self.socketPathValue
            self.service = nil
            self.platform = nil
            self.socketPathValue = nil
            self.runningProfileIDValue = nil
            self.activePortValue = nil
            return (s, p, sock)
        }
        try? currentService?.close()
        currentPlatform?.stop()
        if let currentSocket, !currentSocket.isEmpty {
            try? FileManager.default.removeItem(atPath: currentSocket)
        }
    }

    private func waitForSocket(_ path: String) -> Bool {
        for _ in 0..<60 {
            if FileManager.default.fileExists(atPath: path) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return FileManager.default.fileExists(atPath: path)
    }

    private func applySelection(
        socketPath: String,
        groupSelections: [String: String],
        globalNode: String?,
        mode: TrafficMode?
    ) throws {
        if let client = ClashNewAPIClient(socketPath, LocalAPIHandler(), nil) {
            defer { client.close() }
            var error: NSError?
            let groups = client.getGroups(&error)
            if let data = groups.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let entries = json["proxies"] as? [[String: Any]] {
                for entry in entries {
                    guard let name = entry["name"] as? String, name != "GLOBAL",
                          groupSelections[name] == nil,
                          let type = (entry["type"] as? String)?.lowercased() else { continue }
                    switch type {
                    case "selector", "select":
                        if let first = (entry["all"] as? [String])?.first {
                            _ = ClashSelectProxy(name, first, nil)
                        }
                    case "urltest", "url-test", "fallback":
                        if let fixed = entry["fixed"] as? String, !fixed.isEmpty {
                            _ = ClashUnfixProxy(name, nil)
                        }
                    default:
                        break
                    }
                }
            }
            if let mode {
                _ = try? client.setMode(mode.rawValue)
            }
        }
        for (group, node) in groupSelections.sorted(by: { $0.key < $1.key }) where group != "GLOBAL" {
            _ = ClashSelectProxy(group, node, nil)
        }
        guard mode == .global else { return }
        guard let node = globalNode, !node.isEmpty else {
            throw Failure.core("全局模式需要选择一个代理节点。")
        }
        if !ClashSelectProxy("GLOBAL", node, nil) {
            throw Failure.core("无法设置全局代理节点。")
        }
    }
}

private nonisolated final class LocalAPIHandler: NSObject, ClashAPIClientHandlerProtocol {
    func connected() {}
    func disconnected(_ message: String?) {}
    func writeConnections(_ message: String?) {}
    func writeLogs(_ message: String?) {}
    func writeMemory(_ message: String?) {}
    func writeMode(_ message: String?) {}
    func writeTraffic(_ message: String?) {}
}

private nonisolated final class LocalPlatform: NSObject, ClashPlatformInterfaceProtocol {
    private let pathQueue = DispatchQueue(label: "com.luckyfish.LuckyClash.local.path")
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var listener: (any ClashInterfaceUpdateListenerProtocol)?
    private var interfaceIndex: UInt32 = 0
    private var interfaceName = ""
    private var pathExpensive = false
    private var pathConstrained = false
    private var pathSupportsIPv4 = true
    private var pathSupportsIPv6 = false
    private var firstPathArrived = false
    private let firstPath = DispatchSemaphore(value: 0)
    private var tunDescriptors: [Int32] = []

    func startPathMonitor() {
        if monitor != nil { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(path)
        }
        self.monitor = monitor
        monitor.start(queue: pathQueue)
        _ = firstPath.wait(timeout: .now() + 2)
    }

    func writeLog(_ message: String?) {}

    func tunFailed(_ reason: String?) {}

    func openTun(
        _ options: (any ClashTunOptionsProtocol)?,
        ret0_: UnsafeMutablePointer<Int32>?
    ) throws {
        guard let ret0_ else { throw MacLocalClashEngine.Failure.core("缺少 TUN 描述符") }
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            throw MacLocalClashEngine.Failure.core("无法创建本地内核描述符")
        }
        lock.withLock { tunDescriptors = pair }
        ret0_.pointee = pair[0]
    }

    func usePlatformAutoDetectControl() -> Bool { true }

    func autoDetectControl(_ fd: Int32) throws {
        let index = lock.withLock { interfaceIndex }
        guard index != 0 else { return }
        var value = index
        let size = socklen_t(MemoryLayout<UInt32>.size)
        _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &value, size)
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &value, size)
    }

    func startDefaultInterfaceMonitor(
        _ listener: (any ClashInterfaceUpdateListenerProtocol)?
    ) throws {
        let snapshot = lock.withLock { () -> (String, UInt32, Bool, Bool, Bool, Bool) in
            self.listener = listener
            return (interfaceName, interfaceIndex, pathExpensive, pathConstrained, pathSupportsIPv4, pathSupportsIPv6)
        }
        listener?.updateDefaultInterface(
            snapshot.0,
            interfaceIndex: Int32(bitPattern: snapshot.1),
            isExpensive: snapshot.2,
            isConstrained: snapshot.3,
            supportsIPv4: snapshot.4,
            supportsIPv6: snapshot.5
        )
    }

    func closeDefaultInterfaceMonitor(
        _ listener: (any ClashInterfaceUpdateListenerProtocol)?
    ) throws {
        lock.withLock { self.listener = nil }
    }

    func getInterfaces() throws -> any ClashNetworkInterfaceIteratorProtocol {
        LocalEmptyInterfaceIterator()
    }

    func underNetworkExtension() -> Bool { true }

    func stop() {
        monitor?.cancel()
        monitor = nil
        let descriptors = lock.withLock { () -> [Int32] in
            let current = tunDescriptors
            tunDescriptors = []
            listener = nil
            return current
        }
        for descriptor in descriptors where descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    deinit { stop() }

    private func update(_ path: Network.NWPath) {
        let interface = path.status == .satisfied
            ? path.availableInterfaces.first { !$0.name.hasPrefix("utun") && $0.type != .loopback }
            : nil
        let name = interface?.name ?? ""
        let index = name.isEmpty ? 0 : if_nametoindex(name)

        let (listener, shouldSignal) = lock.withLock { () -> ((any ClashInterfaceUpdateListenerProtocol)?, Bool) in
            let signal = !firstPathArrived && index != 0
            if signal { firstPathArrived = true }
            interfaceName = name
            interfaceIndex = index
            pathExpensive = path.isExpensive
            pathConstrained = path.isConstrained
            pathSupportsIPv4 = path.supportsIPv4
            pathSupportsIPv6 = path.supportsIPv6
            return (self.listener, signal)
        }
        listener?.updateDefaultInterface(
            name,
            interfaceIndex: Int32(bitPattern: index),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6
        )
        if shouldSignal { firstPath.signal() }
    }
}

private nonisolated final class LocalEmptyInterfaceIterator: NSObject, ClashNetworkInterfaceIteratorProtocol {
    func hasNext() -> Bool { false }
    func len() -> Int32 { 0 }
    func next() -> ClashNetworkInterface? { nil }
}
