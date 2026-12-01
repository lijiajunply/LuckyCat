import Foundation
import Darwin

/// Platform policy shared by the application and its provider. No public-directory fallback.
nonisolated enum PlatformEnvironment {
    static var appGroup: String {
        #if os(macOS)
        return Bundle.main.object(forInfoDictionaryKey: "LuckyClashAppGroup") as? String
            ?? "8G4H6J3XHN.com.luckyfish.LuckyClashMac"
        #else
        return "group.com.luckyfish.LuckyClash"
        #endif
    }

    static var providerIdentifier: String {
        #if os(macOS)
        return "com.luckyfish.LuckyClashMac.Tunnel"
        #else
        return "com.luckyfish.LuckyClash.PacketTunnel"
        #endif
    }

    static var memoryBudget: Int64 {
        #if os(macOS)
        return 128 * 1024 * 1024
        #else
        return 48 * 1024 * 1024
        #endif
    }

    static var protectedWriteOptions: Data.WritingOptions {
        #if os(macOS)
        return [.atomic]
        #else
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #endif
    }

    static var isTesting: Bool {
        #if DEBUG && os(macOS)
        return ProcessInfo.processInfo.environment["LUCKYCLASH_TESTING"] == "1"
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.arguments.contains("--ui-testing")
        #else
        return false
        #endif
    }

    static var applicationSupportDirectory: URL {
        #if os(macOS)
        if isTesting { return testDirectory.appending(path: "App", directoryHint: .isDirectory) }
        return URL.applicationSupportDirectory.appending(path: "com.luckyfish.LuckyClashMac", directoryHint: .isDirectory)
        #else
        return URL.applicationSupportDirectory
        #endif
    }

    private static var testDirectory: URL {
        let session = ProcessInfo.processInfo.environment["LUCKYCLASH_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        let suffix = session?.uuidString ?? String(getpid())
        return FileManager.default.temporaryDirectory.appending(path: "LuckyClashTests-" + suffix, directoryHint: .isDirectory)
    }

    static func sharedContainer() throws -> URL {
        if isTesting {
            let root = testDirectory.appending(path: "Shared", directoryHint: .isDirectory)
            try privateDirectory(root)
            return root
        }
        #if LUCKYCLASH_MAC_TUNNEL
        guard let root = MacTunnelSession.root else { throw PrototypeError.sharedContainerUnavailable }
        return root
        #elseif targetEnvironment(simulator)
        return URL.applicationSupportDirectory
        #else
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw PrototypeError.sharedContainerUnavailable
        }
        return root
        #endif
    }

    static func privateDirectory(_ url: URL) throws {
        #if os(macOS)
        let manager = FileManager.default
        try manager.createDirectory(at: url, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw PrototypeError.sharedContainerUnavailable
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    static func write(_ data: Data, to url: URL) throws {
        #if os(macOS)
        if FileManager.default.fileExists(atPath: url.path),
           try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw PrototypeError.profileStorage
        }
        try privateDirectory(url.deletingLastPathComponent())
        #endif
        #if os(macOS)
        let temporary = url.deletingLastPathComponent().appending(path: ".write-" + UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw PrototypeError.profileStorage }
        defer { Darwin.close(descriptor); unlink(temporary.path) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw PrototypeError.profileStorage }
                offset += count
            }
        }
        guard fsync(descriptor) == 0, rename(temporary.path, url.path) == 0 else { throw PrototypeError.profileStorage }
        #else
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: protectedWriteOptions)
        #endif
    }

    static func read(_ url: URL, maximumBytes: Int) throws -> Data {
        #if os(macOS)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw PrototypeError.missingConfiguration }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= maximumBytes,
              let data = try handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else {
            throw PrototypeError.missingConfiguration
        }
        return data
        #else
        let data = try Data(contentsOf: url)
        guard data.count <= maximumBytes else { throw PrototypeError.missingConfiguration }
        return data
        #endif
    }

    static func controlSocket(in root: URL) throws -> String {
        let path = root.appending(path: "clash.sock").path
        guard path.utf8.count < 104 else { throw PrototypeError.sharedContainerUnavailable }
        return path
    }
}
