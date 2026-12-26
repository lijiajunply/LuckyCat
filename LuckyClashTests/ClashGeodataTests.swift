import CryptoKit
import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

@Suite(.serialized) struct ClashGeodataTests {
    @Test func scheduledRefreshReturnsImmediatelyAndCoalescesUntilCancelled() async throws {
        let queue = ClashGeodata.RefreshQueue()
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = Data("cached".utf8)
        try original.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }

        let scheduled = await queue.schedule(at: destination) {
            try await Task.sleep(for: .seconds(30))
            return Data("replacement".utf8)
        }
        #expect(scheduled)
        let duplicate = await queue.schedule(at: destination) { Data() }
        #expect(!duplicate)
        await queue.cancel(at: destination)
        #expect(try Data(contentsOf: destination) == original)
    }

    private enum TestFailure: Error { case download }

    /// The test host is the real app, so its files and settings stay untouched.
    private func withIsolatedStorage(_ body: (URL, UserDefaults) async throws -> Void) async throws {
        let suite = "ClashGeodataTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(directory, defaults)
    }

    @Test func bundledFilesMatchTheirManifestAndLoadInTheCore() throws {
        let manifest = try #require(ClashGeodata.bundledManifest)
        #expect(Set(manifest.sha256.keys) == [ClashGeodata.geoIPFileName, ClashGeodata.geoSiteFileName])
        for (name, digest) in manifest.sha256 {
            let data = try #require(try ClashGeodata.bundledData(name))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest)
            try ClashGeodata.validate(data, name: name)
        }
        #expect(try ClashGeodata.bundledData(ClashGeodata.geoIPDatabaseFileName) == nil)
    }

    @Test func bundledCopyIsRecognizedUntilADownloadReplacesIt() async throws {
        try await withIsolatedStorage { directory, defaults in
            let file = directory.appendingPathComponent(ClashGeodata.geoSiteFileName)
            #expect(try await ClashGeodata.installBundled(ClashGeodata.geoSiteFileName, at: file, defaults: defaults))
            #expect(ClashGeodata.isBundledCopy(file, defaults: defaults))
            // Scheduled updates compare this date, so it must be the content's age.
            let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            #expect(modified == ClashGeodata.bundledManifest?.updated)

            let content = try Data(contentsOf: file)
            try await ClashGeodata.install(destination: file, canUseExistingOnFailure: false) { content }
            #expect(!ClashGeodata.isBundledCopy(file, defaults: defaults))
            let database = directory.appendingPathComponent(ClashGeodata.geoIPDatabaseFileName)
            #expect(try await !ClashGeodata.installBundled(
                ClashGeodata.geoIPDatabaseFileName, at: database, defaults: defaults
            ))
        }
    }

    @Test func onlyMirrorsOfTheBundledFileUseIt() {
        let name = ClashGeodata.geoIPFileName
        func matches(_ url: String?, override: String = "") -> Bool {
            ClashGeodata.matchesBundledSource(
                name, override: override, requirements: [.init(kind: "geoip", format: "dat", url: url)]
            )
        }
        #expect(matches(nil))
        #expect(matches("https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat"))
        #expect(matches("https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat"))
        #expect(!matches("https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip-lite.dat"))
        #expect(!matches("https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat"))
        #expect(!matches(nil, override: "https://example.com/geoip.dat"))
        #expect(!matches(nil, override: "http://example.com/geoip.dat"))
    }

    // An unusable custom address must not block the first connection either.
    @Test(arguments: ["", "http://example.com/geo.dat"])
    func firstUseNeedsNoDownload(customSource: String) async throws {
        let yaml = "geodata-mode: true\nrules:\n  - GEOIP,CN,DIRECT\n  - GEOSITE,cn,DIRECT\n  - MATCH,DIRECT"
        try await withIsolatedStorage { directory, defaults in
            defaults.set(customSource, forKey: ClashGeodata.geoIPSourceKey)
            defaults.set(customSource, forKey: ClashGeodata.geoSiteSourceKey)
            try await ClashGeodata.ensure(yaml: yaml, directory: directory, defaults: defaults)
            for name in [ClashGeodata.geoIPFileName, ClashGeodata.geoSiteFileName] {
                // Marked only for the bundled copy, so nothing was downloaded.
                #expect(ClashGeodata.isBundledCopy(directory.appendingPathComponent(name), defaults: defaults))
            }
        }
    }

    @Test func equivalentDefaultSourcesHaveFallbacks() throws {
        for name in ["GeoIP.dat", "GeoSite.dat", "geoip.metadb"] {
            let urls = ClashGeodata.sources(for: name, configured: nil)
            #expect(urls.count == 2)
            #expect(urls.first?.host == "cdn.jsdelivr.net")
            #expect(urls.last?.host == "github.com")
            #expect(ClashGeodata.sources(for: name, configured: urls.last) == urls)
            let custom = try #require(URL(string: "https://example.com/custom.dat"))
            #expect(ClashGeodata.sources(for: name, configured: custom) == [custom])
        }
    }

    @MainActor @Test func cancellationsDoNotOfferVPNRecovery() {
        let cancelled = CancellationError() as NSError
        #expect(PrototypeVPN.issue(for: CancellationError()) == nil)
        #expect(PrototypeVPN.issue(for: NSError(domain: cancelled.domain, code: cancelled.code)) == nil)
        #expect(PrototypeVPN.issue(for: ClashGeodata.Failure.download("GeoIP.dat")) == .remote)
    }

    @Test func validatesDownloadedGeodataBeforeReplacement() throws {
        // GeoIPList containing CN and 1.1.1.0/24 in protobuf form.
        let valid = Data([0x0a, 0x0e, 0x0a, 0x02, 0x43, 0x4e, 0x12, 0x08,
                          0x0a, 0x04, 0x01, 0x01, 0x01, 0x00, 0x10, 0x18])
        try ClashGeodata.validate(valid, name: ClashGeodata.geoIPFileName)
        #expect(throws: (any Error).self) {
            try ClashGeodata.validate(Data(repeating: 0x61, count: 1024), name: ClashGeodata.geoIPFileName)
        }
        #expect(throws: (any Error).self) {
            try ClashGeodata.validate(valid, name: "unexpected")
        }
    }

    @Test func detectsGeodataUsingCoreResourcePlan() {
        let dnsOnly = """
        dns:
          enable: true
          nameserver-policy:
            'geosite:cn': [223.5.5.5]
        rules:
          - MATCH,DIRECT
        """
        #expect(ClashGeodata.requirements(for: dnsOnly).map(\.kind) == ["geosite"])
        let ipDat = "geodata-mode: true\nrules:\n  - GEOIP,CN,DIRECT\n  - MATCH,DIRECT"
        let ipDatabase = "geodata-mode: false\nrules:\n  - GEOIP,CN,DIRECT\n  - MATCH,DIRECT"
        #expect(ClashGeodata.requirements(for: ipDat).first?.format == "dat")
        #expect(ClashGeodata.requirements(for: ipDatabase).first?.format == "mmdb")
        #expect(!ClashGeodata.isRequired("# GEOIP,CN,DIRECT\nrules:\n  - MATCH,DIRECT"))
    }

    @Test func automaticUpdateKeepsUsableResourceButExplicitUpdateReportsFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(ClashGeodata.geoIPFileName)
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = Data([0x0a, 0x0e, 0x0a, 0x02, 0x43, 0x4e, 0x12, 0x08,
                          0x0a, 0x04, 0x01, 0x01, 0x01, 0x00, 0x10, 0x18])
        var old = Data()
        for _ in 0..<7000 { old.append(entry) }
        try old.write(to: file)
        try await ClashGeodata.install(destination: file, canUseExistingOnFailure: true) {
            throw TestFailure.download
        }
        #expect(try Data(contentsOf: file) == old)
        do {
            try await ClashGeodata.install(destination: file, canUseExistingOnFailure: false) {
                throw TestFailure.download
            }
            Issue.record("An explicit update must report download failure")
        } catch TestFailure.download { }
        #expect(try Data(contentsOf: file) == old)
        try Data(repeating: 0x42, count: 110 * 1024).write(to: file, options: .atomic)
        do {
            try await ClashGeodata.install(destination: file, canUseExistingOnFailure: true) {
                throw TestFailure.download
            }
            Issue.record("Corrupt cached data must not satisfy the update")
        } catch TestFailure.download { }
        try FileManager.default.removeItem(at: file)
        do {
            try await ClashGeodata.install(destination: file, canUseExistingOnFailure: true) {
                throw TestFailure.download
            }
            Issue.record("A missing resource cannot satisfy the update")
        } catch TestFailure.download { }
    }
}
