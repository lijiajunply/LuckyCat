import Foundation

nonisolated protocol MacSystemProxyDriver: Sendable {
    func listServices() throws -> [String]
    func enableProxy(service: String, host: String, port: Int, bypassDomains: [String]) throws
    func disableProxy(service: String) throws
}

nonisolated enum MacSystemProxyError: LocalizedError {
    case invalidPort(Int)
    case noNetworkServices
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            "代理端口 \(port) 无效，请使用 1024–65535 之间的端口。"
        case .noNetworkServices:
            "未找到可用的系统网络服务，无法设置系统代理。"
        case .commandFailed(let detail):
            detail.isEmpty ? "修改 macOS 系统代理失败。" : "修改 macOS 系统代理失败：\(detail)"
        }
    }
}

nonisolated struct NetworkSetupProxyDriver: MacSystemProxyDriver {
    private static let networkSetupPath = "/usr/sbin/networksetup"
    private static let ignoredServiceSubstrings = [
        "tailscale", "luckyclash", "wireguard", "utun", "vpn", "zerotier", "clash"
    ]

    func listServices() throws -> [String] {
        let output = try run(["-listallnetworkservices"])
        return Self.parseServices(from: output)
    }

    func enableProxy(service: String, host: String, port: Int, bypassDomains: [String]) throws {
        let portString = String(port)
        _ = try run(["-setwebproxy", service, host, portString])
        _ = try run(["-setsecurewebproxy", service, host, portString])
        _ = try run(["-setsocksfirewallproxy", service, host, portString])
        let bypassArgs = bypassDomains.isEmpty ? ["Empty"] : bypassDomains
        _ = try run(["-setproxybypassdomains", service] + bypassArgs)
    }

    func disableProxy(service: String) throws {
        var firstError: Error?
        for flag in ["-setwebproxystate", "-setsecurewebproxystate", "-setsocksfirewallproxystate"] {
            do {
                _ = try run([flag, service, "off"])
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    static func parseServices(from output: String) -> [String] {
        output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                if line.hasPrefix("*") { return false }
                if line.lowercased().hasPrefix("an asterisk") { return false }
                let lower = line.lowercased()
                return !ignoredServiceSubstrings.contains { lower.contains($0) }
            }
    }

    private func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.networkSetupPath)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw MacSystemProxyError.commandFailed(error.localizedDescription)
        }
        process.waitUntilExit()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        let outText = String(decoding: outData, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = errText.isEmpty ? outText.trimmingCharacters(in: .whitespacesAndNewlines) : errText
            throw MacSystemProxyError.commandFailed(detail)
        }
        return outText
    }
}

nonisolated struct NoOpSystemProxyDriver: MacSystemProxyDriver {
    func listServices() throws -> [String] { ["Wi-Fi"] }
    func enableProxy(service: String, host: String, port: Int, bypassDomains: [String]) throws {}
    func disableProxy(service: String) throws {}
}

/// Manages macOS HTTP / HTTPS / SOCKS system proxy settings cleanly across active network services.
nonisolated final class MacSystemProxyService: @unchecked Sendable {
    static let shared = MacSystemProxyService(
        driver: PlatformEnvironment.isTesting ? NoOpSystemProxyDriver() : NetworkSetupProxyDriver()
    )

    private static let dirtyServicesKey = "macSystemProxyDirtyServices"
    private let driver: any MacSystemProxyDriver
    private let queue = DispatchQueue(label: "com.luckyfish.LuckyClash.systemProxy")
    private let lock = NSLock()
    private var appliedServices: Set<String> = []
    private var currentPort: Int?

    init(driver: any MacSystemProxyDriver) {
        self.driver = driver
        if !PlatformEnvironment.isTesting,
           let saved = UserDefaults.standard.stringArray(forKey: Self.dirtyServicesKey) {
            self.appliedServices = Set(saved)
        }
    }

    var isApplied: Bool {
        lock.withLock { currentPort != nil }
    }

    var activePort: Int? {
        lock.withLock { currentPort }
    }

    func enable(port: Int, bypassDomains: [String]) async throws {
        guard (1024...65535).contains(port) else {
            throw MacSystemProxyError.invalidPort(port)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let services = try driver.listServices()
                    guard !services.isEmpty else {
                        throw MacSystemProxyError.noNetworkServices
                    }
                    var succeeded: [String] = []
                    var lastError: Error?
                    for service in services {
                        do {
                            try driver.enableProxy(
                                service: service,
                                host: "127.0.0.1",
                                port: port,
                                bypassDomains: bypassDomains
                            )
                            succeeded.append(service)
                        } catch {
                            lastError = error
                        }
                    }
                    guard !succeeded.isEmpty else {
                        throw lastError ?? MacSystemProxyError.noNetworkServices
                    }
                    lock.withLock {
                        appliedServices.formUnion(succeeded)
                        currentPort = port
                    }
                    persistDirtyServices()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func disable() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                let tracked = lock.withLock { Array(appliedServices) }
                let services: [String]
                if !tracked.isEmpty {
                    services = tracked
                } else {
                    services = (try? driver.listServices()) ?? []
                }
                var firstError: Error?
                for service in services {
                    do {
                        try driver.disableProxy(service: service)
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
                lock.withLock {
                    appliedServices.removeAll()
                    currentPort = nil
                }
                persistDirtyServices()
                if let firstError {
                    continuation.resume(throwing: firstError)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Best-effort synchronous cleanup used when clearing stale proxy state.
    func disableBestEffort() async {
        try? await disable()
    }

    private func persistDirtyServices() {
        guard !PlatformEnvironment.isTesting else { return }
        let list = lock.withLock { Array(appliedServices).sorted() }
        if list.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.dirtyServicesKey)
        } else {
            UserDefaults.standard.set(list, forKey: Self.dirtyServicesKey)
        }
    }
}
