import Clash
import Foundation

/// Stages the GeoIP / GeoSite files required by the effective configuration.
/// The files are shared by every imported profile and live in the extension's
/// Clash working directory so the core never has to download them while the
/// tunnel is coming up.
enum ClashGeodata {
    nonisolated static let geoIPFileName = "GeoIP.dat"
    nonisolated static let geoSiteFileName = "GeoSite.dat"
    nonisolated static let geoIPDatabaseFileName = "geoip.metadb"
    nonisolated static let geoIPSourceKey = "geoIPSource"
    nonisolated static let geoSiteSourceKey = "geoSiteSource"
    nonisolated static let updateIntervalKey = "geoUpdateIntervalDays"

    enum Failure: LocalizedError {
        case download(String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .download(let name): "无法下载 \(name)，请检查网络后重试。"
            case .invalid(let name): "\(name) 内容无效，请重试。"
            }
        }
    }

    nonisolated private struct Resource: Sendable {
        let name: String
        let urls: [URL]
    }

    nonisolated struct Requirement: Decodable, Equatable {
        let kind: String
        let format: String
        let url: String?
    }

    nonisolated private struct Plan: Decodable {
        let geodata: [Requirement]
    }

    nonisolated private static let defaultGeoIP = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat"
    )!
    nonisolated private static let defaultGeoSite = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat"
    )!
    // GitHub release downloads are throttled or unreachable on some networks,
    // which left users stuck before the tunnel could even start. jsDelivr mirrors
    // the same `release` branch, so try it first and keep GitHub as a fallback.
    nonisolated private static let mirrorGeoIP = URL(
        string: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat"
    )!
    nonisolated private static let mirrorGeoSite = URL(
        string: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat"
    )!
    nonisolated private static let defaultGeoIPDatabase = URL(
        string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb"
    )!
    nonisolated private static let mirrorGeoIPDatabase = URL(
        string: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb"
    )!

    // Only substitute equivalent mirrors of the same upstream file.
    nonisolated static func sources(for name: String, configured: URL?) -> [URL] {
        let defaults: [URL]
        switch name {
        case geoIPFileName: defaults = [mirrorGeoIP, defaultGeoIP]
        case geoSiteFileName: defaults = [mirrorGeoSite, defaultGeoSite]
        case geoIPDatabaseFileName: defaults = [mirrorGeoIPDatabase, defaultGeoIPDatabase]
        default: return []
        }
        guard let configured else { return defaults }
        return defaults.contains(configured) ? defaults : [configured]
    }

    /// Whether the effective source serves the same upstream file as the copy
    /// inside the app. Subscriptions often point `geox-url` at another mirror
    /// of it. Any other source may define categories the bundled file lacks.
    nonisolated static func matchesBundledSource(
        _ name: String, override: String, requirements: [Requirement]
    ) -> Bool {
        let configured: URL?
        if override.isEmpty {
            configured = httpsURL(requirements.first { fileName(for: $0) == name }?.url)
        } else {
            guard let url = httpsURL(override) else { return false }
            configured = url
        }
        guard let path = configured?.path.lowercased() else { return true }
        return path.contains("/metacubex/meta-rules-dat") && path.hasSuffix("/" + name.lowercased())
    }

    nonisolated private static func fileName(for requirement: Requirement) -> String? {
        switch (requirement.kind, requirement.format) {
        case ("geosite", _): geoSiteFileName
        case ("geoip", "dat"): geoIPFileName
        case ("geoip", "mmdb"): geoIPDatabaseFileName
        default: nil
        }
    }

    actor RefreshQueue {
        private var pending: [URL: Task<Void, Never>] = [:]

        @discardableResult
        func schedule(at destination: URL, fetch: @escaping @Sendable () async throws -> Data) -> Bool {
            guard pending[destination] == nil else { return false }
            pending[destination] = Task(priority: .utility) {
                defer { pending[destination] = nil }
                guard !Task.isCancelled else { return }
                try? await install(destination: destination, canUseExistingOnFailure: true, fetch: fetch)
            }
            return true
        }

        func cancel(at destination: URL) async {
            guard let task = pending[destination] else { return }
            task.cancel()
            await task.value
        }
    }

    nonisolated private static let refreshQueue = RefreshQueue()
    nonisolated private static let minimumBytes = 100 * 1024
    nonisolated private static let maximumBytes = 64 * 1024 * 1024
    nonisolated private static let requestTimeout: TimeInterval = 12
    nonisolated private static let resourceTimeout: TimeInterval = 120
    private struct FileStamp: Equatable {
        let size: UInt64
        let modified: Date
        let inode: UInt64
        let device: UInt64
    }
    nonisolated private static let validationLock = NSLock()
    nonisolated(unsafe) private static var validatedFiles: [String: FileStamp] = [:]

    nonisolated static func isRequired(_ yaml: String) -> Bool {
        !requirements(for: yaml).isEmpty
    }

    nonisolated static func requirements(for yaml: String) -> [Requirement] {
        if let box = ClashPlanResourcesForIOS(yaml, nil),
           let plan = try? JSONDecoder().decode(Plan.self, from: Data(box.value.utf8)) {
            return plan.geodata.filter { $0.kind == "geoip" || $0.kind == "geosite" }
        }
        // A malformed or unsupported document should not silently omit a
        // resource that the old rule-based detection would have prepared.
        let upper = yaml.uppercased()
        var fallback: [Requirement] = []
        if upper.contains("GEOIP,") { fallback.append(.init(kind: "geoip", format: "dat", url: nil)) }
        if upper.contains("GEOSITE,") || upper.contains("GEOSITE:") {
            fallback.append(.init(kind: "geosite", format: "dat", url: nil))
        }
        return fallback
    }

    /// `@concurrent` keeps downloads, validation and writes off the main actor;
    /// a plain `nonisolated` async function would run on the caller's actor.
    /// Pass `requirements` when the caller has already planned the document.
    @concurrent nonisolated static func ensure(
        yaml: String, requirements planned: [Requirement]? = nil,
        force: Bool = false, allowAutomaticUpdate: Bool = false,
        directory customDirectory: URL? = nil, defaults: UserDefaults = .standard
    ) async throws {
        try Task.checkCancellation()
        let requirements = planned ?? requirements(for: yaml)
        guard force || !requirements.isEmpty else { return }
        let directory = try customDirectory ?? workingDirectory()
        let customIP = defaults.string(forKey: geoIPSourceKey) ?? ""
        let customSite = defaults.string(forKey: geoSiteSourceKey) ?? ""
        let interval = defaults.integer(forKey: updateIntervalKey)

        let needsIPDat = force || requirements.contains { $0.kind == "geoip" && $0.format == "dat" }
        let needsSite = force || requirements.contains { $0.kind == "geosite" }
        let database = requirements.first { $0.kind == "geoip" && $0.format == "mmdb" }
        var names: [String] = []
        if needsIPDat { names.append(geoIPFileName) }
        if needsSite { names.append(geoSiteFileName) }
        if database != nil { names.append(geoIPDatabaseFileName) }

        // Reading the document's own URLs parses all of it, so do that only
        // when something actually has to be downloaded.
        var documentEndpoints: (geoIP: [URL], geoSite: [URL])?
        for name in names {
            let destination = directory.appending(path: name)
            try Task.checkCancellation()
            if force { await refreshQueue.cancel(at: destination) }
            var existingUsable = !force && isUsable(destination)
            try Task.checkCancellation()
            let override = (name == geoIPFileName ? customIP : name == geoSiteFileName ? customSite : "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sharesBundledSource = matchesBundledSource(name, override: override, requirements: requirements)
            if !force, existingUsable ? hasOutdatedBundledCopy(destination, defaults: defaults) : sharesBundledSource,
               try await installBundled(name, at: destination, defaults: defaults) {
                existingUsable = true
            }
            var due = false
            if existingUsable {
                let modified = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.modificationDate]) as? Date
                let expired = interval > 0
                    && (modified.map { Date().timeIntervalSince($0) >= Double(interval) * 86400 } ?? true)
                // A bundled copy only stands in for a different source until
                // that source can be downloaded.
                due = allowAutomaticUpdate && (expired || (!sharesBundledSource && isBundledCopy(destination, defaults: defaults)))
                if !due { continue }
            }
            let urls: [URL]
            if name == geoIPDatabaseFileName {
                urls = sources(for: name, configured: httpsURL(database?.url))
            } else {
                let isIP = name == geoIPFileName
                if !override.isEmpty {
                    guard let custom = httpsURL(override) else {
                        if due { continue }
                        if !force, try await installBundled(name, at: destination, defaults: defaults) { continue }
                        throw Failure.invalid(name)
                    }
                    urls = [custom]
                } else {
                    let endpoints = documentEndpoints ?? endpoints(from: yaml)
                    documentEndpoints = endpoints
                    let configured = isIP ? endpoints.geoIP : endpoints.geoSite
                    urls = sources(for: name, configured: configured.first)
                }
            }
            let source = Resource(name: name, urls: urls)
            if due {
                await refreshQueue.schedule(at: destination) { try await download(source) }
                continue
            }
            do {
                try await install(destination: destination, canUseExistingOnFailure: false) {
                    try await download(source)
                }
            } catch {
                try Task.checkCancellation()
                guard !force, try await installBundled(name, at: destination, defaults: defaults) else { throw error }
            }
        }
    }

    // MARK: - Bundled copies

    nonisolated struct BundledManifest: Decodable {
        let updated: Date
        let sha256: [String: String]
    }

    nonisolated private static let bundledCopyKeyPrefix = "geoBundledCopy."

    nonisolated static let bundledManifest: BundledManifest? = {
        guard let url = Bundle.main.url(forResource: "Geodata", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BundledManifest.self, from: data)
    }()

    /// The files are stored compressed: about 3 MB instead of 21 MB.
    nonisolated static func bundledData(_ name: String) throws -> Data? {
        guard bundledManifest?.sha256[name] != nil,
              let url = Bundle.main.url(forResource: name, withExtension: "lzma") else { return nil }
        return try (Data(contentsOf: url) as NSData).decompressed(using: .lzma) as Data
    }

    /// Returns false when the app has no usable copy, so the caller can still
    /// download one. Only cancellation throws.
    nonisolated static func installBundled(
        _ name: String, at destination: URL, defaults: UserDefaults = .standard
    ) async throws -> Bool {
        guard let manifest = bundledManifest, manifest.sha256[name] != nil else { return false }
        await refreshQueue.cancel(at: destination)
        do {
            try await install(destination: destination, canUseExistingOnFailure: false) {
                guard let data = try bundledData(name) else { throw Failure.invalid(name) }
                try validate(data, name: name)
                return data
            }
            // Age the copy by its content, so scheduled updates treat it as old.
            try FileManager.default.setAttributes([.modificationDate: manifest.updated], ofItemAtPath: destination.path)
        } catch {
            try Task.checkCancellation()
            return false
        }
        defaults.set(bundledCopyStamp(destination), forKey: bundledCopyKeyPrefix + name)
        return true
    }

    /// A download replaces the file and no longer matches the recorded stamp.
    nonisolated static func isBundledCopy(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        guard let stamp = bundledCopyStamp(url) else { return false }
        return defaults.string(forKey: bundledCopyKeyPrefix + url.lastPathComponent) == stamp
    }

    /// An app update can carry newer files than the copy it installed earlier.
    nonisolated private static func hasOutdatedBundledCopy(_ url: URL, defaults: UserDefaults) -> Bool {
        guard let manifest = bundledManifest, let modified = fileStamp(url)?.modified else { return false }
        return modified < manifest.updated && isBundledCopy(url, defaults: defaults)
    }

    nonisolated private static func bundledCopyStamp(_ url: URL) -> String? {
        fileStamp(url).map { "\($0.size)-\($0.modified.timeIntervalSince1970)" }
    }

    /// Atomic replacement leaves an existing resource usable when a scheduled
    /// refresh fails. Explicit updates and first downloads still report errors.
    nonisolated static func install(
        destination: URL, canUseExistingOnFailure: Bool, fetch: () async throws -> Data
    ) async throws {
        do {
            let data = try await fetch()
            try Task.checkCancellation()
            try data.write(to: destination, options: PlatformEnvironment.protectedWriteOptions)
        } catch {
            try Task.checkCancellation()
            guard canUseExistingOnFailure, isUsable(destination) else { throw error }
        }
    }

    nonisolated struct Status: Identifiable {
        let name: String
        let size: Int64?
        let modified: Date?
        /// The date of the copy inside the app, when that copy is in use or
        /// would be installed by the next connection.
        let bundled: Date?
        var id: String { name }
    }

    nonisolated static func status() throws -> [Status] {
        let directory = try workingDirectory()
        return [geoIPFileName, geoSiteFileName, geoIPDatabaseFileName].map { name in
            let file = directory.appending(path: name)
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value
            let usesBundled = bundledManifest?.sha256[name] != nil && (size == nil || isBundledCopy(file))
            return Status(name: name, size: size, modified: attributes?[.modificationDate] as? Date,
                          bundled: usesBundled ? bundledManifest?.updated : nil)
        }
    }

    nonisolated private static func endpoints(from yaml: String) -> (geoIP: [URL], geoSite: [URL]) {
        guard let box = ClashYamlToJSON(yaml, nil),
              let data = box.value.data(using: .utf8),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let geox = document["geox-url"] as? [String: Any] else {
            return ([], [])
        }
        return (
            httpsURL(geox["geoip"]).map { [$0] } ?? [],
            httpsURL(geox["geosite"]).map { [$0] } ?? []
        )
    }

    nonisolated private static func httpsURL(_ value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string: text),
              url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    nonisolated private static func isUsable(_ url: URL) -> Bool {
        guard let stamp = fileStamp(url), stamp.size >= UInt64(minimumBytes), stamp.size <= UInt64(maximumBytes),
              let (kind, format) = resourceFormat(url.lastPathComponent) else { return false }
        if validationLock.withLock({ validatedFiles[url.path] == stamp }) { return true }
        guard ClashValidateGeodataForIOS(kind, format, url.path, nil), fileStamp(url) == stamp else { return false }
        validationLock.withLock { validatedFiles[url.path] = stamp }
        return true
    }

    nonisolated private static func fileStamp(_ url: URL) -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber else { return nil }
        return FileStamp(size: size.uint64Value, modified: modified, inode: inode.uint64Value, device: device.uint64Value)
    }

    nonisolated private static func resourceFormat(_ name: String) -> (String, String)? {
        switch name {
        case geoIPFileName: ("geoip", "dat")
        case geoSiteFileName: ("geosite", "dat")
        case geoIPDatabaseFileName: ("geoip", "mmdb")
        default: nil
        }
    }

    /// Tries every mirror in order and reports the last failure only once all
    /// of them have been exhausted.
    @concurrent nonisolated private static func download(_ source: Resource) async throws -> Data {
        var lastFailure: Failure = .download(source.name)
        for url in source.urls {
            try Task.checkCancellation()
            do {
                let data = try await fetch(url, name: source.name)
                try Task.checkCancellation()
                try validate(data, name: source.name)
                return data
            } catch let failure as Failure {
                lastFailure = failure
            } catch {
                try Task.checkCancellation()
                lastFailure = .download(source.name)
            }
        }
        throw lastFailure
    }

    /// Validate the staged payload before it can replace a known-good file.
    nonisolated static func validate(_ data: Data, name: String) throws {
        guard let (kind, format) = resourceFormat(name) else { throw Failure.invalid(name) }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("geo-validation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: PlatformEnvironment.protectedWriteOptions)
        var error: NSError?
        guard ClashValidateGeodataForIOS(kind, format, temporary.path, &error) else {
            throw Failure.invalid(name)
        }
    }

    nonisolated private static func fetch(_ url: URL, name: String) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else { throw Failure.invalid(name) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        var request = URLRequest(url: url)
        request.setValue("LuckyClash/1.0", forHTTPHeaderField: "User-Agent")
        // Certificate checks always apply here; the relaxed setting is only
        // for subscription servers.
        let transfer = StreamDownload(
            limit: maximumBytes, originalURL: url, configuration: configuration, verifyCertificate: true
        )
        do {
            let response = try await withTaskCancellationHandler {
                try await transfer.run(request)
            } onCancel: {
                transfer.cancel()
            }
            guard response.headers["content-type"]?.lowercased().contains("html") != true,
                  response.data.count >= minimumBytes else { throw Failure.invalid(name) }
            return response.data
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            if let failure = error as? RemoteImport.Failure, failure == .tooLarge { throw Failure.invalid(name) }
            throw Failure.download(name)
        }
    }

    nonisolated static func workingDirectory() throws -> URL {
        let root = try PlatformEnvironment.sharedContainer()
        // Must match ClashEngine's working path: the core's Unix socket lives at
        // the container root, so no product subdirectory is used.
        let directory = root.appending(path: "working", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(directory)
        return directory
    }
}
