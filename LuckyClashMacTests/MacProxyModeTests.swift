import Darwin
import Foundation
import NetworkExtension
import Testing
@testable import LuckyClashMac

@Suite(.serialized)
struct MacProxyModeTests {
    @Test func configurationPolicyBindsLocalMixedPortOnlyWhenRequested() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "resources")
        let runtime = root.appending(path: "runtime")
        try PlatformEnvironment.privateDirectory(resources)

        let yaml = """
        port: 1234
        socks-port: 5678
        mixed-port: 9999
        allow-lan: true
        external-controller: 0.0.0.0:9090
        proxies:
          - {name: DirectNode, type: socks5, server: 192.0.2.1, port: 1080}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [DirectNode]}
        rules:
          - MATCH,Proxy
        """

        let stripped = try MacConfigurationPolicy.prepare(yaml, resources: resources, runtime: runtime)
        let strippedJSON = try #require(JSONSerialization.jsonObject(with: Data(stripped.utf8)) as? [String: Any])
        #expect(strippedJSON["mixed-port"] == nil)
        #expect(strippedJSON["port"] == nil)
        #expect(strippedJSON["socks-port"] == nil)
        #expect(strippedJSON["allow-lan"] as? Bool == false)

        let withPort = try MacConfigurationPolicy.prepare(yaml, resources: resources, runtime: runtime, localProxyPort: 7890)
        let portJSON = try #require(JSONSerialization.jsonObject(with: Data(withPort.utf8)) as? [String: Any])
        #expect(portJSON["mixed-port"] as? Int == 7890)
        #expect(portJSON["bind-address"] as? String == "127.0.0.1")
        #expect(portJSON["allow-lan"] as? Bool == false)
        #expect(portJSON["port"] == nil)
        #expect(portJSON["external-controller"] == nil)

        #expect(throws: (any Error).self) {
            _ = try MacConfigurationPolicy.prepare(yaml, resources: resources, runtime: runtime, localProxyPort: 80)
        }
        #expect(throws: (any Error).self) {
            _ = try MacConfigurationPolicy.prepare(yaml, resources: resources, runtime: runtime, localProxyPort: 70000)
        }
    }

    @Test func networkSetupParserSkipsHeaderDisabledAndVPNServices() {
        let sample = """
        An asterisk (*) denotes that a network service is disabled.
        Ethernet
        *Disabled LAN
        USB 10/100 LAN
        Wi-Fi
        Tailscale
        LuckyClash VPN
        """
        let parsed = NetworkSetupProxyDriver.parseServices(from: sample)
        #expect(parsed == ["Ethernet", "USB 10/100 LAN", "Wi-Fi"])
    }

    @Test func systemProxyServiceEnablesAndDisablesAcrossActiveServices() async throws {
        let driver = RecordingSystemProxyDriver(services: ["Wi-Fi", "Ethernet"])
        let service = MacSystemProxyService(driver: driver)

        try await service.enable(port: 7891, bypassDomains: ["localhost", "127.0.0.1"])
        #expect(service.isApplied)
        #expect(service.activePort == 7891)
        #expect(driver.enabledCalls.count == 2)
        #expect(driver.enabledCalls.allSatisfy { $0.host == "127.0.0.1" && $0.port == 7891 })

        try await service.disable()
        #expect(!service.isApplied)
        #expect(service.activePort == nil)
        #expect(Set(driver.disabledServices) == Set(["Wi-Fi", "Ethernet"]))
    }

    @Test func localClashEngineStartsBindsMixedPortAndStopsCleanly() async throws {
        let port = try pickUnusedLoopbackPort()
        let yaml = """
        mode: rule
        proxies:
          - {name: TestNode, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: test}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [TestNode, DIRECT]}
        rules:
          - MATCH,Proxy
        """
        let profileID = UUID()
        try await MacLocalClashEngine.shared.start(
            configurationText: yaml,
            profileID: profileID,
            groupSelections: ["Proxy": "TestNode"],
            selectedNode: "TestNode",
            mode: .rule,
            port: port
        )
        defer {
            Task { await MacLocalClashEngine.shared.stop() }
        }

        #expect(MacLocalClashEngine.shared.isRunning)
        #expect(MacLocalClashEngine.shared.runningProfileID == profileID)
        #expect(MacLocalClashEngine.shared.activePort == port)
        #expect(ClashLiveClient.socketPath == MacLocalClashEngine.shared.activeSocketPath)
        #expect(canConnectLoopback(port: port))

        await MacLocalClashEngine.shared.stop()
        #expect(!MacLocalClashEngine.shared.isRunning)
        #expect(MacLocalClashEngine.shared.activeSocketPath == nil)
    }

    @Test @MainActor func vpnSystemProxyModeRunsLocalCoreWithoutTunnelAndCleansUp() async throws {
        let port = try pickUnusedLoopbackPort()
        let driver = RecordingSystemProxyDriver(services: ["Wi-Fi"])
        let proxyService = MacSystemProxyService(driver: driver)
        let tunnel = CountingTunnelController()
        let suiteName = "com.luckyfish.LuckyClashMacTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: TunnelNetworkOptions.macTunEnabled)
        defaults.set(true, forKey: TunnelNetworkOptions.macSystemProxyEnabled)
        defaults.set(port, forKey: TunnelNetworkOptions.macProxyPort)

        let vpn = PrototypeVPN(tunnel: tunnel, systemProxy: proxyService, proxyDefaults: defaults)
        await vpn.refresh()
        let originalLibrary = vpn.library
        defer {
            for profile in vpn.library.profiles where !originalLibrary.profiles.contains(where: { $0.id == profile.id }) {
                if let revision = profile.clashRevision { ClashTunnelStore.remove(revision: revision) }
                if let revision = profile.effectiveRevision { ClashTunnelStore.remove(revision: revision) }
            }
            try? originalLibrary.save()
        }

        let yaml = """
        proxies:
          - {name: NodeA, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: test}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [NodeA, DIRECT]}
        rules:
          - MATCH,Proxy
        """
        await vpn.stage(Data(yaml.utf8))
        #expect(await vpn.saveImport(named: "LocalProxyProfile", selectedNode: "NodeA"))

        await vpn.connect()
        #expect(vpn.status == .connected)
        #expect(vpn.isLocalCoreRunning)
        #expect(vpn.systemProxyApplied)
        #expect(tunnel.prepareCount == 0)
        #expect(tunnel.startCount == 0)
        #expect(driver.enabledCalls.last?.port == port)

        await vpn.setSystemProxyEnabled(false)
        #expect(!vpn.systemProxyEnabled)
        #expect(!vpn.systemProxyApplied)
        #expect(vpn.status == .connected)
        #expect(driver.disabledServices.contains("Wi-Fi"))

        await vpn.setSystemProxyEnabled(true)
        #expect(vpn.systemProxyEnabled)
        #expect(vpn.systemProxyApplied)

        try await vpn.disconnectForTermination()
        #expect(vpn.status == .disconnected)
        #expect(!vpn.isLocalCoreRunning)
        #expect(!vpn.systemProxyApplied)
    }

    private func pickUnusedLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        #expect(gotName == 0)
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private func canConnectLoopback(port: Int) -> Bool {
        for _ in 0..<20 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { return false }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            Darwin.close(fd)
            if result == 0 { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
}

private nonisolated final class RecordingSystemProxyDriver: MacSystemProxyDriver, @unchecked Sendable {
    struct Call: Sendable {
        let service: String
        let host: String
        let port: Int
        let bypassDomains: [String]
    }

    private let lock = NSLock()
    private let services: [String]
    private var enabled: [Call] = []
    private var disabled: [String] = []

    init(services: [String]) {
        self.services = services
    }

    var enabledCalls: [Call] { lock.withLock { enabled } }
    var disabledServices: [String] { lock.withLock { disabled } }

    func listServices() throws -> [String] { services }

    func enableProxy(service: String, host: String, port: Int, bypassDomains: [String]) throws {
        lock.withLock {
            enabled.append(Call(service: service, host: host, port: port, bypassDomains: bypassDomains))
        }
    }

    func disableProxy(service: String) throws {
        lock.withLock { disabled.append(service) }
    }
}

@MainActor
private final class CountingTunnelController: TunnelController {
    var prepareCount = 0
    var startCount = 0
    func prepare() async throws { prepareCount += 1 }
    func load() async throws -> NETunnelProviderManager? { nil }
    func save(_ manager: NETunnelProviderManager) async throws {}
    func start(_ session: NETunnelProviderSession) throws { startCount += 1 }
    func stop(_ connection: NEVPNConnection) {}
}
