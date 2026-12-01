import Foundation

/// Stores the complete Clash configuration that the packet tunnel hands to the
/// Clash core. Configuration files contain proxy credentials, so they live in
/// the shared App Group container with file protection and never in logs.
nonisolated enum ClashTunnelStore {
    static let maximumConfigurationBytes = 8 * 1024 * 1024

    static let engineKey = "engine"
    static let engineClash = "clash"
    static let profileKey = "profileID"
    static let revisionKey = "clashRevision"
    static let selectedGroupKey = "clashSelectedGroup"
    static let selectedNodeKey = "clashSelectedNode"
    static let selectionsKey = "clashSelections"
    static let modeKey = "clashMode"

    static func save(_ text: String, profileID: UUID, revision: UUID) throws {
        guard let data = text.data(using: .utf8),
              !data.isEmpty, data.count <= maximumConfigurationBytes else {
            throw PrototypeError.missingConfiguration
        }
        let url = try file(for: revision)
        try PlatformEnvironment.write(data, to: url)
    }

    static func load(profileID: UUID, revision: UUID) throws -> String {
        let url = try file(for: revision)
        guard let data = try? PlatformEnvironment.read(url, maximumBytes: maximumConfigurationBytes),
              data.count <= maximumConfigurationBytes,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw PrototypeError.missingConfiguration
        }
        return text
    }

    static func remove(revision: UUID) {
        if let url = try? file(for: revision) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func file(for revision: UUID) throws -> URL {
        let root = try PlatformEnvironment.sharedContainer()
        let directory = root.appending(path: "ClashConfigs", directoryHint: .isDirectory)
        try PlatformEnvironment.privateDirectory(directory)
        return directory.appending(path: revision.uuidString + ".yaml")
    }
}
