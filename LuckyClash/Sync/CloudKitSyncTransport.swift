import CloudKit
import Foundation

/// Concrete `CloudSyncTransport` backed by Apple's native `CKSyncEngine` in the
/// user's CloudKit Private Database (`LuckyClashSyncZone`).
@MainActor
final class CloudKitSyncTransport: CloudSyncTransport {
    private let containerIdentifier: String
    private let zoneID: CKRecordZone.ID
    private let metadataStore: SyncMetadataStore
    private weak var delegate: (any CloudSyncTransportDelegate)?

    private var container: CKContainer?
    private var engine: CKSyncEngine?
    private var engineDelegate: EngineDelegateBridge?
    private var activeTempAssetURLs: [URL] = []

    init(
        containerIdentifier: String = CloudSyncConstants.containerIdentifier,
        zoneName: String = CloudSyncConstants.zoneName,
        metadataStore: SyncMetadataStore
    ) {
        self.containerIdentifier = containerIdentifier
        self.zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        self.metadataStore = metadataStore
    }

    func setDelegate(_ delegate: (any CloudSyncTransportDelegate)?) {
        self.delegate = delegate
    }

    func accountStatus() async -> CloudSyncAccountStatus {
        let container = resolvedContainer()
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                return .available
            case .noAccount:
                return .noAccount
            case .restricted:
                return .restricted
            case .couldNotDetermine:
                return .couldNotDetermine("")
            case .temporarilyUnavailable:
                return .temporarilyUnavailable("")
            @unknown default:
                return .couldNotDetermine("未知的 iCloud 账号状态。")
            }
        } catch {
            return .couldNotDetermine(error.localizedDescription)
        }
    }

    func start() async {
        guard engine == nil else { return }
        let container = resolvedContainer()
        let database = container.privateCloudDatabase

        let stateSerialization: CKSyncEngine.State.Serialization? = metadataStore.engineStateSerialization.flatMap { data in
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
        }

        let bridge = EngineDelegateBridge(transport: self)
        let configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: stateSerialization,
            delegate: bridge
        )
        let syncEngine = CKSyncEngine(configuration)
        self.engineDelegate = bridge
        self.engine = syncEngine

        if stateSerialization == nil {
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
    }

    func stop() async {
        engine = nil
        engineDelegate = nil
        cleanupTempAssets()
    }

    func scheduleSave(recordIDs: [String]) {
        guard let engine, !recordIDs.isEmpty else { return }
        let changes: [CKSyncEngine.PendingRecordZoneChange] = recordIDs.map { name in
            .saveRecord(CKRecord.ID(recordName: name, zoneID: zoneID))
        }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    func scheduleDelete(recordIDs: [String]) {
        guard let engine, !recordIDs.isEmpty else { return }
        let changes: [CKSyncEngine.PendingRecordZoneChange] = recordIDs.map { name in
            .deleteRecord(CKRecord.ID(recordName: name, zoneID: zoneID))
        }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    func fetchChangesNow() async throws {
        if engine == nil {
            await start()
        }
        guard let engine else { return }
        try await engine.fetchChanges()
        try await engine.sendChanges()
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo) != nil else { return }
        try? await fetchChangesNow()
    }

    func resetLocalState() async {
        await stop()
        metadataStore.engineStateSerialization = nil
    }

    // MARK: - Internal Engine Event Handling

    private func resolvedContainer() -> CKContainer {
        if let container { return container }
        let created = CKContainer(identifier: containerIdentifier)
        container = created
        return created
    }

    fileprivate func handleEngineEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard self.engine === syncEngine else { return }
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                delegate?.transportDidUpdateEngineState(data)
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                delegate?.transportDidChangeAccount(.signIn)
            case .switchAccounts:
                delegate?.transportDidChangeAccount(.switchAccounts)
            case .signOut:
                delegate?.transportDidChangeAccount(.signOut)
            @unknown default:
                delegate?.transportDidChangeAccount(.signIn)
            }

        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where deletion.zoneID == zoneID {
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            }

        case .fetchedRecordZoneChanges(let changes):
            let matchingRecords = changes.modifications
                .map(\.record)
                .filter { $0.recordID.zoneID == zoneID }
            var assetURLs: [String: URL] = [:]
            for record in matchingRecords {
                if let asset = record["yamlAsset"] as? CKAsset, let fileURL = asset.fileURL {
                    assetURLs[record.recordID.recordName] = fileURL
                }
            }
            let preloadedAssets = assetURLs.isEmpty ? [:] : await Self.loadAssetData(from: assetURLs)
            guard self.engine === syncEngine else { return }

            var payloads: [SyncRecordPayload] = []
            var systemFields: [String: Data] = [:]
            for record in matchingRecords {
                let name = record.recordID.recordName
                if let payload = Self.decodeRecord(record, preloadedAssetData: preloadedAssets[name]) {
                    payloads.append(payload)
                    systemFields[name] = Self.archiveSystemFields(of: record)
                }
            }
            if !payloads.isEmpty {
                await delegate?.transportDidReceiveRecords(payloads, systemFields: systemFields)
            }
            let deletedNames = changes.deletions
                .filter { $0.recordID.zoneID == zoneID }
                .map(\.recordID.recordName)
            if !deletedNames.isEmpty {
                await delegate?.transportDidReceiveDeletions(deletedNames)
            }

        case .sentRecordZoneChanges(let sent):
            for record in sent.savedRecords {
                let fields = Self.archiveSystemFields(of: record)
                let hash = (record["contentHash"] as? String) ?? ""
                delegate?.transportDidSaveRecord(
                    recordName: record.recordID.recordName,
                    systemFields: fields,
                    contentHash: hash
                )
            }
            for deletedID in sent.deletedRecordIDs {
                delegate?.transportDidDeleteRecord(recordName: deletedID.recordName)
            }
            for failed in sent.failedRecordSaves {
                await handleFailedRecordSave(failed, syncEngine: syncEngine)
            }
            cleanupTempAssets()

        case .willFetchChanges, .willSendChanges:
            delegate?.transportDidBeginSyncActivity()

        case .didFetchChanges, .didSendChanges:
            delegate?.transportDidEndSyncActivity()

        case .sentDatabaseChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges:
            break

        @unknown default:
            break
        }
    }

    private func handleFailedRecordSave(
        _ failed: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) async {
        let recordName = failed.record.recordID.recordName
        let error = failed.error
        switch error.code {
        case .serverRecordChanged:
            if let serverRecord = error.serverRecord {
                let preloadedAsset: Data?
                if let asset = serverRecord["yamlAsset"] as? CKAsset, let fileURL = asset.fileURL {
                    preloadedAsset = await Self.loadAssetData(from: [recordName: fileURL])[recordName]
                } else {
                    preloadedAsset = nil
                }
                if let payload = Self.decodeRecord(serverRecord, preloadedAssetData: preloadedAsset) {
                    let fields = Self.archiveSystemFields(of: serverRecord)
                    await delegate?.transportDidEncounterServerConflict(
                        recordName: recordName,
                        serverRecord: payload,
                        serverSystemFields: fields
                    )
                } else {
                    delegate?.transportDidFail(recordName: recordName, error: .serverRecordChanged(recordName: recordName))
                }
            } else {
                delegate?.transportDidFail(recordName: recordName, error: .serverRecordChanged(recordName: recordName))
            }

        case .zoneNotFound:
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(failed.record.recordID)])
            delegate?.transportDidFail(recordName: recordName, error: .zoneNotFound)

        case .unknownItem:
            metadataStore.setSystemFields(nil, for: recordName)
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(failed.record.recordID)])

        case .quotaExceeded:
            delegate?.transportDidFail(recordName: recordName, error: .quotaExceeded)

        case .requestRateLimited:
            let retryAfter = error.retryAfterSeconds ?? 30
            delegate?.transportDidFail(recordName: recordName, error: .rateLimited(retryAfter: retryAfter))

        case .notAuthenticated:
            delegate?.transportDidFail(recordName: recordName, error: .notAuthenticated)

        case .networkUnavailable, .networkFailure:
            delegate?.transportDidFail(recordName: recordName, error: .networkUnavailable)

        default:
            delegate?.transportDidFail(recordName: recordName, error: .unknown(error.localizedDescription))
        }
    }

    fileprivate func buildNextRecordZoneChangeBatch(
        context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard self.engine === syncEngine else { return nil }
        let scope = context.options.scope
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pendingChanges.isEmpty else { return nil }

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pendingChanges) { recordID in
            let record = await self.buildCKRecord(for: recordID)
            if record == nil {
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            }
            return record
        }
    }

    private func buildCKRecord(for recordID: CKRecord.ID) async -> CKRecord? {
        guard let built = await delegate?.transportBuildRecord(for: recordID.recordName) else {
            return nil
        }
        return await encodeRecordAsync(built.payload, systemFields: built.systemFields, recordID: recordID)
    }

    // MARK: - CKRecord Serialization

    private func encodeRecordAsync(
        _ payload: SyncRecordPayload,
        systemFields: Data?,
        recordID: CKRecord.ID
    ) async -> CKRecord {
        let tempAssetURL: URL?
        if case .profile(let item) = payload, let yamlData = item.yamlAssetData {
            let url = await Self.writeTempAssetAsync(yamlData)
            if let url {
                activeTempAssetURLs.append(url)
            }
            tempAssetURL = url
        } else {
            tempAssetURL = nil
        }

        let record: CKRecord
        if let systemFields,
           let restored = Self.restoreRecord(from: systemFields),
           restored.recordType == payload.recordType,
           restored.recordID == recordID {
            record = restored
        } else {
            record = CKRecord(recordType: payload.recordType, recordID: recordID)
        }

        switch payload {
        case .profile(let item):
            record["schemaVersion"] = item.schemaVersion as CKRecordValue
            record["profileID"] = item.profileID.uuidString as CKRecordValue
            record["encryptionMode"] = item.encryptionMode.rawValue as CKRecordValue
            record["encryptedMetadata"] = item.encryptedMetadata as CKRecordValue
            record["contentHash"] = item.contentHash as CKRecordValue
            record["modifiedAt"] = item.modifiedAt as CKRecordValue
            record["modifiedByDevice"] = item.modifiedByDevice as CKRecordValue
            record["deletedAt"] = item.deletedAt as CKRecordValue?
            if let tempAssetURL {
                record["yamlAsset"] = CKAsset(fileURL: tempAssetURL)
            } else {
                record["yamlAsset"] = nil
            }

        case .globalOverrides(let item):
            record["schemaVersion"] = item.schemaVersion as CKRecordValue
            record["encryptionMode"] = item.encryptionMode.rawValue as CKRecordValue
            record["encryptedPayload"] = item.encryptedPayload as CKRecordValue
            record["contentHash"] = item.contentHash as CKRecordValue
            record["modifiedAt"] = item.modifiedAt as CKRecordValue
            record["modifiedByDevice"] = item.modifiedByDevice as CKRecordValue

        case .groupSelections(let item):
            record["schemaVersion"] = item.schemaVersion as CKRecordValue
            record["encryptionMode"] = item.encryptionMode.rawValue as CKRecordValue
            record["selectedProfileID"] = item.selectedProfileID?.uuidString as CKRecordValue?
            record["trafficMode"] = item.trafficMode.rawValue as CKRecordValue
            record["encryptedSelections"] = item.encryptedSelections as CKRecordValue
            record["contentHash"] = item.contentHash as CKRecordValue
            record["modifiedAt"] = item.modifiedAt as CKRecordValue
            record["modifiedByDevice"] = item.modifiedByDevice as CKRecordValue

        case .preferences(let item):
            record["schemaVersion"] = item.schemaVersion as CKRecordValue
            record["encryptionMode"] = item.encryptionMode.rawValue as CKRecordValue
            record["encryptedPayload"] = item.encryptedPayload as CKRecordValue
            record["contentHash"] = item.contentHash as CKRecordValue
            record["modifiedAt"] = item.modifiedAt as CKRecordValue
            record["modifiedByDevice"] = item.modifiedByDevice as CKRecordValue
        }

        return record
    }

    static func decodeRecord(_ record: CKRecord, preloadedAssetData: Data? = nil) -> SyncRecordPayload? {
        let schemaVersion = (record["schemaVersion"] as? Int64) ?? CloudSyncConstants.schemaVersion
        let modeRaw = (record["encryptionMode"] as? String) ?? SyncEncryptionMode.iCloudKeychain.rawValue
        let encryptionMode = SyncEncryptionMode(rawValue: modeRaw) ?? .iCloudKeychain
        let modifiedAt = (record["modifiedAt"] as? Date) ?? record.modificationDate ?? Date()
        let modifiedByDevice = (record["modifiedByDevice"] as? String) ?? "其他设备"
        let contentHash = (record["contentHash"] as? String) ?? ""

        switch record.recordType {
        case CloudSyncConstants.RecordType.profile:
            guard let idString = record["profileID"] as? String,
                  let profileID = UUID(uuidString: idString),
                  let encryptedMetadata = record["encryptedMetadata"] as? Data else {
                return nil
            }
            let yamlAssetData: Data?
            if let preloadedAssetData {
                yamlAssetData = preloadedAssetData
            } else if let asset = record["yamlAsset"] as? CKAsset, let fileURL = asset.fileURL {
                yamlAssetData = try? Data(contentsOf: fileURL)
            } else {
                yamlAssetData = nil
            }
            return .profile(ProfileSyncRecord(
                schemaVersion: schemaVersion,
                profileID: profileID,
                encryptionMode: encryptionMode,
                encryptedMetadata: encryptedMetadata,
                yamlAssetData: yamlAssetData,
                contentHash: contentHash,
                modifiedAt: modifiedAt,
                modifiedByDevice: modifiedByDevice,
                deletedAt: record["deletedAt"] as? Date
            ))

        case CloudSyncConstants.RecordType.globalOverrides:
            guard let encryptedPayload = record["encryptedPayload"] as? Data else { return nil }
            return .globalOverrides(GlobalOverridesSyncRecord(
                schemaVersion: schemaVersion,
                encryptionMode: encryptionMode,
                encryptedPayload: encryptedPayload,
                contentHash: contentHash,
                modifiedAt: modifiedAt,
                modifiedByDevice: modifiedByDevice
            ))

        case CloudSyncConstants.RecordType.groupSelections:
            guard let encryptedSelections = record["encryptedSelections"] as? Data else { return nil }
            let selectedID = (record["selectedProfileID"] as? String).flatMap(UUID.init(uuidString:))
            let mode = (record["trafficMode"] as? String).flatMap(TrafficMode.init(rawValue:)) ?? .rule
            return .groupSelections(GroupSelectionsSyncRecord(
                schemaVersion: schemaVersion,
                encryptionMode: encryptionMode,
                selectedProfileID: selectedID,
                trafficMode: mode,
                encryptedSelections: encryptedSelections,
                contentHash: contentHash,
                modifiedAt: modifiedAt,
                modifiedByDevice: modifiedByDevice
            ))

        case CloudSyncConstants.RecordType.preferences:
            guard let encryptedPayload = record["encryptedPayload"] as? Data else { return nil }
            return .preferences(PreferencesSyncRecord(
                schemaVersion: schemaVersion,
                encryptionMode: encryptionMode,
                encryptedPayload: encryptedPayload,
                contentHash: contentHash,
                modifiedAt: modifiedAt,
                modifiedByDevice: modifiedByDevice
            ))

        default:
            return nil
        }
    }

    static func archiveSystemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func restoreRecord(from systemFields: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else {
            return nil
        }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }

    @concurrent private static func loadAssetData(from urls: [String: URL]) async -> [String: Data] {
        var loaded: [String: Data] = [:]
        loaded.reserveCapacity(urls.count)
        for (name, url) in urls {
            if let data = try? Data(contentsOf: url) {
                loaded[name] = data
            }
        }
        return loaded
    }

    @concurrent private static func writeTempAssetAsync(_ data: Data) async -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "LuckyClashSyncAssets", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appending(path: UUID().uuidString + ".bin")
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func cleanupTempAssets() {
        guard !activeTempAssetURLs.isEmpty else { return }
        let urls = activeTempAssetURLs
        activeTempAssetURLs.removeAll()
        Task.detached(priority: .utility) {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

private final class EngineDelegateBridge: NSObject, CKSyncEngineDelegate, @unchecked Sendable {
    private weak var transport: CloudKitSyncTransport?

    init(transport: CloudKitSyncTransport) {
        self.transport = transport
    }

    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await transport?.handleEngineEvent(event, syncEngine: syncEngine)
    }

    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await transport?.buildNextRecordZoneChangeBatch(context: context, syncEngine: syncEngine)
    }
}

/// Safe no-op transport used in tests or previews when CloudKit should never be touched.
@MainActor
final class NoOpCloudSyncTransport: CloudSyncTransport {
    func setDelegate(_ delegate: (any CloudSyncTransportDelegate)?) {}
    func accountStatus() async -> CloudSyncAccountStatus { .noAccount }
    func start() async {}
    func stop() async {}
    func scheduleSave(recordIDs: [String]) {}
    func scheduleDelete(recordIDs: [String]) {}
    func fetchChangesNow() async throws {}
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async {}
    func resetLocalState() async {}
}
