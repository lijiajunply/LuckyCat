import Foundation

/// Atomically persists CloudKit sync state, record system fields (changeTag),
/// content hashes, pending local edits, 30-day soft-delete tombstones,
/// conflict items, and audit history.
@MainActor
final class SyncMetadataStore {
    struct Snapshot: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        var options: CloudSyncOptions = CloudSyncOptions()
        var engineStateSerialization: Data? = nil
        var hasCompletedInitialSync: Bool = false
        var lastSyncedAt: Date? = nil
        var lastSyncedDevice: String? = nil
        var recordSystemFields: [String: Data] = [:]
        var lastSyncedHashes: [String: String] = [:]
        var pendingLocalChanges: [String: Date] = [:]
        var lastModifiedDates: [String: Date] = [:]
        var tombstones: [String: Date] = [:] // profileUUIDString -> deletedAt
        var conflicts: [SyncConflictItem] = []
        var history: [SyncHistoryEntry] = []
    }

    private let fileURL: URL
    private let maxHistoryEntries = 100
    private(set) var snapshot: Snapshot
    private var batchDepth = 0
    private var needsPersist = false

    func performBatch(_ updates: () -> Void) {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0 && needsPersist {
                needsPersist = false
                persist()
            }
        }
        updates()
    }

    init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? PlatformEnvironment.applicationSupportDirectory
            .appending(path: "CloudSync", directoryHint: .isDirectory)
            .appending(path: "metadata.json")
        self.fileURL = resolvedURL
        self.snapshot = Self.loadSnapshot(from: resolvedURL)
    }

    var options: CloudSyncOptions {
        get { snapshot.options }
        set {
            snapshot.options = newValue
            persist()
        }
    }

    var engineStateSerialization: Data? {
        get { snapshot.engineStateSerialization }
        set {
            snapshot.engineStateSerialization = newValue
            persist()
        }
    }

    var hasCompletedInitialSync: Bool {
        get { snapshot.hasCompletedInitialSync }
        set {
            snapshot.hasCompletedInitialSync = newValue
            persist()
        }
    }

    var lastSyncedAt: Date? { snapshot.lastSyncedAt }
    var lastSyncedDevice: String? { snapshot.lastSyncedDevice }
    var conflicts: [SyncConflictItem] { snapshot.conflicts }
    var history: [SyncHistoryEntry] { snapshot.history }
    var pendingLocalChanges: [String: Date] { snapshot.pendingLocalChanges }

    func systemFields(for recordName: String) -> Data? {
        snapshot.recordSystemFields[recordName]
    }

    func setSystemFields(_ data: Data?, for recordName: String) {
        snapshot.recordSystemFields[recordName] = data
        persist()
    }

    func lastSyncedHash(for recordName: String) -> String? {
        snapshot.lastSyncedHashes[recordName]
    }

    func setLastSyncedHash(_ hash: String?, for recordName: String) {
        snapshot.lastSyncedHashes[recordName] = hash
        persist()
    }

    func lastModifiedDate(for recordName: String) -> Date? {
        snapshot.lastModifiedDates[recordName]
    }

    func setLastModifiedDate(_ date: Date?, for recordName: String) {
        snapshot.lastModifiedDates[recordName] = date
        persist()
    }

    func markPendingLocalChange(for recordName: String, at date: Date) {
        snapshot.pendingLocalChanges[recordName] = date
        snapshot.lastModifiedDates[recordName] = date
        persist()
    }

    func clearPendingLocalChange(for recordName: String) {
        guard snapshot.pendingLocalChanges.removeValue(forKey: recordName) != nil else { return }
        persist()
    }

    func hasPendingLocalChange(for recordName: String) -> Bool {
        snapshot.pendingLocalChanges[recordName] != nil
    }

    func pendingLocalChangeDate(for recordName: String) -> Date? {
        snapshot.pendingLocalChanges[recordName]
    }

    func recordSuccessfulSync(at date: Date, device: String?) {
        snapshot.lastSyncedAt = date
        if let device, !device.isEmpty {
            snapshot.lastSyncedDevice = device
        }
        persist()
    }

    // MARK: - Tombstones

    func tombstoneDate(for profileID: UUID) -> Date? {
        snapshot.tombstones[profileID.uuidString]
    }

    func recordTombstone(for profileID: UUID, deletedAt: Date) {
        let key = profileID.uuidString
        if let existing = snapshot.tombstones[key], existing >= deletedAt {
            return
        }
        snapshot.tombstones[key] = deletedAt
        persist()
    }

    func clearTombstone(for profileID: UUID) {
        guard snapshot.tombstones.removeValue(forKey: profileID.uuidString) != nil else { return }
        persist()
    }

    /// Returns profile IDs whose soft-delete tombstones have exceeded the 30-day retention window
    /// and removes them from local metadata.
    func pruneExpiredTombstones(now: Date = Date()) -> [UUID] {
        let cutoff = now.addingTimeInterval(-CloudSyncConstants.tombstoneRetentionInterval)
        var expired: [UUID] = []
        for (rawID, deletedAt) in snapshot.tombstones where deletedAt <= cutoff {
            if let uuid = UUID(uuidString: rawID) {
                expired.append(uuid)
            }
            snapshot.tombstones.removeValue(forKey: rawID)
            let recordName = CloudSyncConstants.RecordName.profilePrefix + rawID
            snapshot.recordSystemFields.removeValue(forKey: recordName)
            snapshot.lastSyncedHashes.removeValue(forKey: recordName)
            snapshot.pendingLocalChanges.removeValue(forKey: recordName)
        }
        if !expired.isEmpty {
            persist()
        }
        return expired
    }

    // MARK: - Conflicts & History

    func appendConflict(_ conflict: SyncConflictItem) {
        snapshot.conflicts.insert(conflict, at: 0)
        if snapshot.conflicts.count > 50 {
            snapshot.conflicts = Array(snapshot.conflicts.prefix(50))
        }
        persist()
    }

    func resolveConflict(id: UUID) {
        guard let index = snapshot.conflicts.firstIndex(where: { $0.id == id }) else { return }
        snapshot.conflicts[index].resolved = true
        persist()
    }

    func clearResolvedConflicts() {
        snapshot.conflicts.removeAll { $0.resolved }
        persist()
    }

    func appendHistory(_ entry: SyncHistoryEntry) {
        snapshot.history.insert(entry, at: 0)
        if snapshot.history.count > maxHistoryEntries {
            snapshot.history = Array(snapshot.history.prefix(maxHistoryEntries))
        }
        persist()
    }

    // MARK: - Account / Full Reset

    /// Clears CloudKit engine state, changeTags, and synced hashes when switching
    /// Apple IDs or forcing a clean re-sync, while preserving user sync options.
    func resetCloudState(preserveTombstones: Bool = false) {
        snapshot.engineStateSerialization = nil
        snapshot.hasCompletedInitialSync = false
        snapshot.recordSystemFields.removeAll()
        snapshot.lastSyncedHashes.removeAll()
        snapshot.pendingLocalChanges.removeAll()
        if !preserveTombstones {
            snapshot.tombstones.removeAll()
        }
        persist()
    }

    func clearRecordMetadata(for recordName: String) {
        snapshot.recordSystemFields.removeValue(forKey: recordName)
        snapshot.lastSyncedHashes.removeValue(forKey: recordName)
        snapshot.pendingLocalChanges.removeValue(forKey: recordName)
        snapshot.lastModifiedDates.removeValue(forKey: recordName)
        persist()
    }

    // MARK: - Persistence

    private func persist() {
        if batchDepth > 0 {
            needsPersist = true
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try PlatformEnvironment.write(data, to: fileURL)
        } catch {
            // Non-fatal: sync will reconcile on next run if disk write fails.
        }
    }

    private static func loadSnapshot(from url: URL) -> Snapshot {
        guard let data = try? Data(contentsOf: url) else { return Snapshot() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Snapshot.self, from: data)) ?? Snapshot()
    }
}
