#if os(macOS)
import Foundation
import Darwin

nonisolated enum MacSessionPolicy {
    static func mayControl(owner: uid_t?, console: uid_t?, peer: uid_t) -> Bool {
        guard let owner, owner >= 501 else { return false }
        return owner == console && owner == peer
    }

    static func validateContainer(_ root: URL, home: URL, group: String, owner: uid_t) throws {
        let expected = home.appending(path: "Library/Group Containers").appending(path: group)
        guard root.standardizedFileURL.path == expected.standardizedFileURL.path,
              root.resolvingSymlinksInPath().path == root.standardizedFileURL.path else {
            throw PrototypeError.sharedContainerUnavailable
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == owner,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else { throw PrototypeError.sharedContainerUnavailable }
    }
}
#endif
