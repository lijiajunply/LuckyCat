import Darwin
import Foundation
import NetworkExtension
import Testing
@testable import LuckyClashMac

@Suite(.serialized)
struct MacPlatformTests {
    @Test @MainActor func sourceEditsRebuildDependentsAndKeepThemWhenGenerationFails() async throws {
        #expect(PlatformEnvironment.isTesting)
        let controller = FakeTunnelController()
        let vpn = PrototypeVPN(tunnel: controller)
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
          - {name: Node, type: socks5, server: 192.0.2.1, port: 1080}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [Node]}
        rules: [MATCH,Proxy]
        """
        await vpn.stage(Data(yaml.utf8))
        #expect(await vpn.saveImport(named: "Source", selectedNode: ""))
        let source = try #require(vpn.library.selectedProfile)
        let recipe = CustomProfileRecipe(
            sourceProfileIDs: [source.id], manualLinks: "",
            groups: [.init(name: "Proxy", type: "select", members: ["Node"], providers: [], testURL: "")],
            rules: ["MATCH,Proxy"], sourceRevisions: [source.id: try #require(source.clashRevision)]
        )
        await vpn.stage(Data(yaml.utf8))
        #expect(await vpn.saveImport(named: "Dependent", selectedNode: "", customRecipe: recipe))
        let dependent = try #require(vpn.library.selectedProfile)

        #expect(await vpn.saveConfiguration(yaml.replacingOccurrences(of: "192.0.2.1", with: "192.0.2.2"), for: source))
        let refreshed = try #require(vpn.library.profiles.first { $0.id == dependent.id })
        #expect(refreshed.clashRevision != dependent.clashRevision)
        #expect(try await vpn.configurationText(for: refreshed).contains("192.0.2.2"))
        #expect(refreshed.customRecipe?.sourcesChanged(in: vpn.library.profiles) == false)

        let latestSource = try #require(vpn.library.profiles.first { $0.id == source.id })
        #expect(await vpn.saveConfiguration(yaml.replacingOccurrences(of: "Node", with: "Renamed"), for: latestSource))
        let unchanged = try #require(vpn.library.profiles.first { $0.id == dependent.id })
        #expect(unchanged.clashRevision == refreshed.clashRevision)
        #expect(try await vpn.configurationText(for: unchanged).contains("192.0.2.2"))
        #expect(unchanged.customRecipe?.sourcesChanged(in: vpn.library.profiles) == true)
        #expect(vpn.message?.contains("未能联动更新") == true)
        #expect(vpn.issue == nil)
        #expect(controller.startCount == 0)
    }

    @Test func privateAtomicWriteAndSymlinkRejection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "private.yaml")
        try PlatformEnvironment.write(Data("secret".utf8), to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "secret")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try PlatformEnvironment.write(Data("replacement".utf8), to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "replacement")
        let link = root.appending(path: "link.yaml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: (any Error).self) { try PlatformEnvironment.write(Data(), to: link) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "replacement")
    }

    @Test func rejectsOversizedUnixSocketPath() {
        let root = URL(fileURLWithPath: "/" + String(repeating: "x", count: 105))
        #expect(throws: (any Error).self) { try PlatformEnvironment.controlSocket(in: root) }
    }

    @Test func binaryTransportPreservesBytesAndReportsClosedPeer() throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[0]); Darwin.close(pair[1]) }
        var flag: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        #expect(MacControlTransport.writeAll(payload, to: pair[0]))
        var buffer = [UInt8](repeating: 0, count: payload.count)
        #expect(recv(pair[1], &buffer, buffer.count, MSG_WAITALL) == payload.count)
        #expect(Data(buffer) == payload)
        Darwin.close(pair[1])
        pair[1] = -1
        let sent = MacControlTransport.writeAll(payload, to: pair[0])
        #expect(!sent)
    }

    @Test func rejectsOtherUsersAndInactiveSessions() {
        #expect(MacSessionPolicy.mayControl(owner: 501, console: 501, peer: 501))
        #expect(!MacSessionPolicy.mayControl(owner: 501, console: 502, peer: 501))
        #expect(!MacSessionPolicy.mayControl(owner: 501, console: 501, peer: 502))
        #expect(!MacSessionPolicy.mayControl(owner: nil, console: 501, peer: 501))
        #expect(!MacSessionPolicy.mayControl(owner: 501, console: nil, peer: 501))
        #expect(!MacSessionPolicy.mayControl(owner: 0, console: 0, peer: 0))
    }

    @Test @MainActor func backupRestoresPortableProfilesWithFreshRevisions() async throws {
        let controller = FakeTunnelController()
        let vpn = PrototypeVPN(tunnel: controller)
        await vpn.refresh()
        let yaml = """
        proxies:
          - {name: Test, type: ss, server: 192.0.2.1, port: 443, cipher: aes-128-gcm, password: test}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [Test]}
        rules:
          - MATCH,Proxy
        """
        await vpn.stage(Data(yaml.utf8))
        let node = try #require(vpn.imported.first)
        #expect(await vpn.saveImport(named: "Portable", selectedNode: node.id))
        let original = try #require(vpn.library.selectedProfile)
        let storedYAML = try await vpn.configurationText(for: original)
        let defaults = InMemoryDefaults()
        defaults.set("custom", forKey: RemoteImport.userAgentModeKey)
        let backup = try vpn.exportBackup(password: "test-password", defaults: defaults)
        defaults.set("meta", forKey: RemoteImport.userAgentModeKey)
        defaults.set("ExampleClient/1", forKey: RemoteImport.customUserAgentKey)
        try await vpn.restoreBackup(backup, password: "test-password", defaults: defaults)
        #expect(defaults.string(forKey: RemoteImport.userAgentModeKey) == "custom")
        #expect(defaults.object(forKey: RemoteImport.customUserAgentKey) == nil)
        let restored = try #require(vpn.library.selectedProfile)
        #expect(restored.id == original.id)
        #expect(restored.name == original.name)
        #expect(restored.clashRevision != original.clashRevision)
        #expect(try await vpn.configurationText(for: restored) == storedYAML)
        #expect(controller.startCount == 0)
        if let revision = original.clashRevision { ClashTunnelStore.remove(revision: revision) }
        if let revision = restored.clashRevision { ClashTunnelStore.remove(revision: revision) }
        if let revision = original.effectiveRevision { ClashTunnelStore.remove(revision: revision) }
        if let revision = restored.effectiveRevision { ClashTunnelStore.remove(revision: revision) }
        try? FileManager.default.removeItem(at: PlatformEnvironment.applicationSupportDirectory.appending(path: "Profiles.json"))
    }

    @Test func runtimeConfigRemovesListenersAndConfinesProviderFiles() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "resources")
        let runtime = root.appending(path: "runtime")
        try PlatformEnvironment.privateDirectory(resources)
        let yaml = """
        mixed-port: 7890
        external-controller: 0.0.0.0:9090
        allow-lan: true
        dns: {listen: '0.0.0.0:53', enable: true}
        proxy-providers:
          Remote: {type: http, url: 'https://example.com/nodes.yaml', path: '/etc/unsafe'}
        rules: [MATCH,DIRECT]
        """
        let text = try MacConfigurationPolicy.prepare(yaml, resources: resources, runtime: runtime)
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(json["mixed-port"] == nil)
        #expect(json["external-controller"] == nil)
        #expect(json["allow-lan"] as? Bool == false)
        #expect((json["dns"] as? [String: Any])?["listen"] == nil)
        let providers = try #require(json["proxy-providers"] as? [String: [String: Any]])
        let path = try #require(providers["Remote"]?["path"] as? String)
        #expect(path.hasPrefix(runtime.appending(path: "working/providers").path + "/"))
        let unsafe = "proxy-providers: {Local: {type: file, path: '/etc/passwd'}}"
        #expect(throws: (any Error).self) {
            try MacConfigurationPolicy.prepare(unsafe, resources: resources, runtime: runtime)
        }
    }

    @Test func stagesGeodataOnlyWhenTheSourceChanged() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "resources"), runtime = root.appending(path: "runtime")
        try PlatformEnvironment.privateDirectory(resources)
        let source = resources.appending(path: "GeoIP.dat")
        let staged = runtime.appending(path: "working/GeoIP.dat")
        func inode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: staged.path)[.systemFileNumber] as? Int
        }
        try Data("first".utf8).write(to: source)
        try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
        let first = try inode()
        try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
        #expect(try inode() == first)

        // Same size, different content and date.
        try Data("other".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(5)], ofItemAtPath: source.path)
        try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
        #expect(try String(contentsOf: staged, encoding: .utf8) == "other")

        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: staged)
        #expect(throws: (any Error).self) {
            try MacConfigurationPolicy.stageGeodata(from: resources, runtime: runtime)
        }
    }

    @Test @MainActor func overridesAreStagedPerProfileAndRemovedWhenCleared() async throws {
        let vpn = PrototypeVPN(tunnel: FakeTunnelController())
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
          - {name: Node, type: socks5, server: 192.0.2.1, port: 1080}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [Node]}
        rules:
          - MATCH,Proxy
        """
        await vpn.stage(Data(yaml.utf8))
        #expect(!vpn.busy)
        #expect(await vpn.saveImport(named: "Overridden", selectedNode: ""))
        #expect(!vpn.busy)
        let id = try #require(vpn.library.selectedProfile).id
        var overrides = ConfigurationOverrides.empty
        overrides.prependRules = ["DOMAIN,example.com,DIRECT"]
        try await vpn.saveOverrides(overrides, profileID: id)
        let overridden = try #require(vpn.library.profiles.first { $0.id == id })
        #expect(overridden.effectiveRevision != nil)
        #expect(try await vpn.effectiveConfiguration(for: overridden).contains("DOMAIN,example.com,DIRECT"))
        #expect(try await !vpn.configurationText(for: overridden).contains("DOMAIN,example.com,DIRECT"))

        // Updating the document keeps the override and composes it again.
        #expect(await vpn.saveConfiguration(yaml.replacingOccurrences(of: "192.0.2.1", with: "192.0.2.9"), for: overridden))
        let updated = try #require(vpn.library.profiles.first { $0.id == id })
        let effective = try await vpn.effectiveConfiguration(for: updated)
        #expect(effective.contains("192.0.2.9") && effective.contains("DOMAIN,example.com,DIRECT"))

        try await vpn.saveOverrides(.empty, profileID: id)
        #expect(vpn.library.profiles.first { $0.id == id }?.effectiveRevision == nil)
        #expect(!vpn.busy)
    }

    @Test @MainActor func preparationFailureEndsBusyStateWithoutStartingVPN() async {
        let controller = FakeTunnelController()
        controller.preparationFailure = MacSystemExtensionService.Failure(message: "授权被拒绝")
        let vpn = PrototypeVPN(tunnel: controller)
        await vpn.connect()
        #expect(!vpn.busy)
        #expect(!vpn.requestingConnection)
        #expect(vpn.connectionPreparation == nil)
        #expect(vpn.message == "授权被拒绝")
        #expect(controller.startCount == 0)
        #expect(controller.saveCount == 0)
    }

    @Test @MainActor func quitChecksExistingManagerEvenWithoutVisibleWindow() async throws {
        let controller = FakeTunnelController()
        let vpn = PrototypeVPN(tunnel: controller)
        try await vpn.disconnectForTermination()
        #expect(controller.loadCount == 2)
        #expect(controller.startCount == 0)
    }

    @Test @MainActor func activationRequiresApplicationsDirectory() {
        #expect(MacSystemExtensionService.validInstallation(URL(fileURLWithPath: "/Applications/LuckyClashMac.app")))
        #expect(!MacSystemExtensionService.validInstallation(URL(fileURLWithPath: "/tmp/LuckyClashMac.app")))
        #expect(!MacSystemExtensionService.validInstallation(URL(fileURLWithPath: "/Applications/Other/LuckyClashMac.app")))
    }
}

@MainActor
private final class FakeTunnelController: TunnelController {
    var preparationFailure: Error?
    var loadCount = 0
    var saveCount = 0
    var startCount = 0
    func prepare() async throws { if let preparationFailure { throw preparationFailure } }
    func load() async throws -> NETunnelProviderManager? { loadCount += 1; return nil }
    func save(_ manager: NETunnelProviderManager) async throws { saveCount += 1 }
    func start(_ session: NETunnelProviderSession) throws { startCount += 1 }
    func stop(_ connection: NEVPNConnection) {}
}
