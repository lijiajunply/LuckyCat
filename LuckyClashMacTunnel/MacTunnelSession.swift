import Foundation
import Darwin

/// Pins each running provider to one logged-in user's private group directory.
nonisolated enum MacTunnelSession {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var session: (uid: uid_t, root: URL)?
    static var owner: uid_t? { lock.withLock { session?.uid } }
    static var root: URL? { lock.withLock { session?.root } }

    static func claim(_ configuration: [String: Any]) throws {
        guard let number = configuration["macOwnerUID"] as? NSNumber,
              let path = configuration["macContainerPath"] as? String else {
            throw PrototypeError.missingConfiguration
        }
        let uid = number.uint32Value
        guard MacControlTransport.consoleUID == uid, let entry = getpwuid(uid) else {
            throw PrototypeError.sharedContainerUnavailable
        }
        let home = String(cString: entry.pointee.pw_dir)
        let root = URL(fileURLWithPath: path).standardizedFileURL
        try MacSessionPolicy.validateContainer(root, home: URL(fileURLWithPath: home),
                                               group: PlatformEnvironment.appGroup, owner: uid)
        try lock.withLock {
            if let session, session.uid != uid { throw PrototypeError.activeConfiguration }
            session = (uid, root)
        }
    }
    static func release() { lock.withLock { session = nil } }

    /// The actual core socket stays root-private; the app reaches it only via authenticated XPC.
    static func runtimeDirectory() throws -> URL {
        guard let owner else { throw PrototypeError.sharedContainerUnavailable }
        let root = URL(fileURLWithPath: "/Library/Application Support/com.luckyfish.LuckyClashMac/\(owner)", isDirectory: true)
        guard root.resolvingSymlinksInPath().path == root.path else { throw PrototypeError.sharedContainerUnavailable }
        try PlatformEnvironment.privateDirectory(root)
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
            throw PrototypeError.sharedContainerUnavailable
        }
        return root
    }
}
