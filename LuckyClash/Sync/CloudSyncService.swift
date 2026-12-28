import Foundation
import Observation

@MainActor
protocol CloudSyncLibraryHost: AnyObject {
    var currentLibrary: ProfileLibrary { get }
    var isLibraryLoaded: Bool { get }
    var isConnectionActive: Bool { get }
    var activeRunningProfileID: UUID? { get }
    func loadYAMLForSync(profile: Profile) -> String?
    func loadYAMLForSyncAsync(profile: Profile) async -> String?
    func applyRemoteProfile(
        metadata: SyncProfileMetadata,
        yaml: String,
        preserveLocalSelections: Bool
    ) async throws -> Profile
    func createConflictCopyProfile(
        metadata: SyncProfileMetadata,
        yaml: String,
        conflictName: String
    ) async throws -> Profile
    func applyRemoteProfileDeletion(profileID: UUID) async -> Bool
    func applyRemoteGlobalOverrides(_ overrides: ConfigurationOverrides?) async throws
    func applyRemoteGroupSelections(
        selectedProfileID: UUID?,
        trafficMode: TrafficMode,
        selections: [UUID: [String: String]]
    ) async throws
    func reloadActiveConfigurationForSync() async throws
}

extension CloudSyncLibraryHost {
    func loadYAMLForSyncAsync(profile: Profile) async -> String? {
        loadYAMLForSync(profile: profile)
    }
}

/// Coordinates iCloud automatic sync: 1.5s local change debouncing, SHA-256
/// anti-loop deduplication, initial safe merge, profile conflict-copy creation,
/// overrides/preferences LWW merge, 30-day soft-delete tombstones, and
/// non-disruptive active-profile hot reload.
@MainActor @Observable
final class CloudSyncService: CloudSyncTransportDelegate {
    private(set) var state: CloudSyncState = .disabled
    private(set) var options: CloudSyncOptions
    private(set) var conflicts: [SyncConflictItem]
    private(set) var history: [SyncHistoryEntry]
    private(set) var pendingRemoteUpdate: CloudSyncRemoteUpdateBanner?
    private(set) var bannerDismissedForSession = false
    private(set) var lastErrorDetail: String?

    var unresolvedConflicts: [SyncConflictItem] {
        conflicts.filter { !$0.resolved }
    }

    var syncedProfileCount: Int {
        host?.currentLibrary.profiles.count ?? 0
    }

    var hasPassphraseConfigured: Bool {
        cryptoBox.hasPassphrase()
    }

    @ObservationIgnored private let transport: any CloudSyncTransport
    @ObservationIgnored private let metadataStore: SyncMetadataStore
    @ObservationIgnored private let cryptoBox: SyncCryptoBox
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let debounceInterval: Duration
    @ObservationIgnored private let nowProvider: () -> Date
    @ObservationIgnored private weak var host: (any CloudSyncLibraryHost)?

    @ObservationIgnored private var isApplyingRemoteChanges = false
    @ObservationIgnored private var isSyncOperationInFlight = false
    @ObservationIgnored private var pendingAccountSwitchSync = false
    @ObservationIgnored private var debouncedRecordIDs: Set<String> = []
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var accountChangeTask: Task<Void, Never>?
    @ObservationIgnored private var rateLimitAttempt = 0
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingLockedRecords: [String: (payload: SyncRecordPayload, systemFields: Data?)] = [:]
    @ObservationIgnored private var started = false

    init(
        transport: (any CloudSyncTransport)? = nil,
        metadataStore: SyncMetadataStore? = nil,
        cryptoBox: SyncCryptoBox = SyncCryptoBox(),
        defaults: UserDefaults = .standard,
        deviceName: String? = nil,
        debounceInterval: Duration = CloudSyncConstants.defaultDebounceInterval,
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        let resolvedStore = metadataStore ?? SyncMetadataStore()
        self.metadataStore = resolvedStore
        self.cryptoBox = cryptoBox
        self.defaults = defaults
        self.deviceName = deviceName ?? SyncDeviceInfo.currentDeviceName
        self.debounceInterval = debounceInterval
        self.nowProvider = nowProvider
        self.options = resolvedStore.options
        self.conflicts = resolvedStore.conflicts
        self.history = resolvedStore.history
        let isRunningUnderTests = PlatformEnvironment.isTesting
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.transport = transport ?? (
            isRunningUnderTests
                ? NoOpCloudSyncTransport()
                : CloudKitSyncTransport(metadataStore: resolvedStore)
        )
        self.transport.setDelegate(self)
        if self.options.enabled {
            self.state = .idle(
                lastSyncedAt: resolvedStore.lastSyncedAt,
                lastDevice: resolvedStore.lastSyncedDevice
            )
        } else {
            self.state = .disabled
        }
    }

    isolated deinit {
        debounceTask?.cancel()
        retryTask?.cancel()
        accountChangeTask?.cancel()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    func attachHost(_ host: any CloudSyncLibraryHost) {
        self.host = host
    }

    // MARK: - Lifecycle & Settings

    func startIfEnabled() async {
        guard options.enabled else {
            state = .disabled
            return
        }
        guard !started else { return }
        started = true
        installDefaultsObserver()
        await verifyAccountAndSync(isInitialActivation: !metadataStore.hasCompletedInitialSync)
    }

    func setEnabled(_ enabled: Bool) async {
        guard options.enabled != enabled else { return }
        var updated = options
        updated.enabled = enabled
        options = updated
        metadataStore.options = updated
        lastErrorDetail = nil

        if enabled {
            started = true
            installDefaultsObserver()
            appendHistory(.system, "已开启 iCloud 自动同步")
            await verifyAccountAndSync(isInitialActivation: !metadataStore.hasCompletedInitialSync)
        } else {
            started = false
            pendingAccountSwitchSync = false
            debounceTask?.cancel()
            debounceTask = nil
            retryTask?.cancel()
            retryTask = nil
            accountChangeTask?.cancel()
            accountChangeTask = nil
            debouncedRecordIDs.removeAll()
            pendingLockedRecords.removeAll()
            removeDefaultsObserver()
            await transport.stop()
            state = .disabled
            appendHistory(.system, "已关闭 iCloud 自动同步（本地数据已保留）")
        }
    }

    func updateOptions(_ transform: (inout CloudSyncOptions) -> Void) async {
        let previous = options
        var updated = options
        transform(&updated)
        guard updated != previous else { return }
        let enabledChanged = updated.enabled != previous.enabled
        options = updated
        metadataStore.options = updated

        if enabledChanged {
            var reverted = updated
            reverted.enabled = previous.enabled
            options = reverted
            metadataStore.options = reverted
            await setEnabled(updated.enabled)
            return
        }

        guard options.enabled else { return }
        if updated.syncProfiles && !previous.syncProfiles {
            scheduleAllLocalProfilesForMerge()
        }
        if updated.syncOverrides && !previous.syncOverrides {
            notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, overridesChanged: true))
        }
        if updated.syncGroupSelections && !previous.syncGroupSelections {
            notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, selectionsChanged: true))
        }
        if updated.syncPreferences && !previous.syncPreferences {
            notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, preferencesChanged: true))
        }
    }

    func switchEncryptionMode(to mode: SyncEncryptionMode, passphrase: String? = nil) async throws {
        if mode == .passphrase {
            if let passphrase, !passphrase.isEmpty {
                try cryptoBox.savePassphrase(passphrase)
            } else if !cryptoBox.hasPassphrase() {
                throw SyncCryptoError.passphraseRequired
            }
        } else if mode == .iCloudKeychain {
            _ = try await cryptoBox.loadOrCreateMasterKeyAsync()
        }

        var updated = options
        updated.encryptionMode = mode
        options = updated
        metadataStore.options = updated
        appendHistory(.system, "已切换加密模式为「\(mode.title)」")

        guard options.enabled else { return }
        // Re-encrypt and upload all local synced records under the new mode.
        await overwriteCloudWithLocal()
    }

    func unlock(passphrase: String) async throws {
        guard !passphrase.isEmpty else { throw SyncCryptoError.passphraseRequired }

        // Validate against any locked record first so an incorrect passphrase is
        // rejected immediately without overwriting stored credentials.
        if let sample = pendingLockedRecords.values.first {
            let ciphertext: Data
            switch sample.payload {
            case .profile(let rec): ciphertext = rec.encryptedMetadata
            case .globalOverrides(let rec): ciphertext = rec.encryptedPayload
            case .groupSelections(let rec): ciphertext = rec.encryptedSelections
            case .preferences(let rec): ciphertext = rec.encryptedPayload
            }
            _ = try await cryptoBox.openAsync(ciphertext, expectedMode: .passphrase, passphraseOverride: passphrase)
        }

        try cryptoBox.savePassphrase(passphrase)
        var updated = options
        updated.encryptionMode = .passphrase
        options = updated
        metadataStore.options = updated
        lastErrorDetail = nil

        let locked = pendingLockedRecords
        pendingLockedRecords.removeAll()
        if !locked.isEmpty {
            let payloads = locked.values.map(\.payload)
            var fieldsMap: [String: Data] = [:]
            for (name, item) in locked {
                if let fields = item.systemFields {
                    fieldsMap[name] = fields
                }
            }
            await transportDidReceiveRecords(payloads, systemFields: fieldsMap)
        }
        if state == .needsPassphrase {
            state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
        }
        appendHistory(.system, "已使用同步口令解锁云端数据")
    }

    func syncNow() async {
        guard options.enabled else { return }
        await flushDebouncedChangesNow()
        await verifyAccountAndSync(isInitialActivation: !metadataStore.hasCompletedInitialSync)
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async {
        guard options.enabled else { return }
        await transport.handleRemoteNotification(userInfo)
    }

    /// Forces local data to overwrite cloud records (and rotates master key if requested).
    func overwriteCloudWithLocal(rotateKeychainKey: Bool = false) async {
        guard options.enabled, let host, host.isLibraryLoaded else { return }
        guard !isSyncOperationInFlight else { return }
        isSyncOperationInFlight = true
        defer { finishSyncOperation() }

        state = .syncing
        lastErrorDetail = nil
        if rotateKeychainKey && options.encryptionMode == .iCloudKeychain {
            _ = try? await cryptoBox.rotateMasterKeyAsync()
        }
        guard options.enabled else { return }

        // Clear lastSyncedHashes so every local entity is treated as needing upload.
        let now = nowProvider()
        var recordIDs: [String] = []
        metadataStore.performBatch {
            for recordName in Array(metadataStore.snapshot.lastSyncedHashes.keys) {
                metadataStore.setLastSyncedHash(nil, for: recordName)
            }
            if options.syncProfiles {
                for profile in host.currentLibrary.profiles where profile.resolvedEngine == .clash {
                    let name = CloudSyncConstants.RecordName.profile(profile.id)
                    metadataStore.markPendingLocalChange(for: name, at: now)
                    recordIDs.append(name)
                }
            }
            if options.syncOverrides {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.globalOverrides, at: now)
                recordIDs.append(CloudSyncConstants.RecordName.globalOverrides)
            }
            if options.syncGroupSelections {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.groupSelections, at: now)
                recordIDs.append(CloudSyncConstants.RecordName.groupSelections)
            }
            if options.syncPreferences {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.preferences, at: now)
                recordIDs.append(CloudSyncConstants.RecordName.preferences)
            }
        }
        pendingLockedRecords.removeAll()
        await transport.start()
        guard options.enabled else { return }
        if !recordIDs.isEmpty {
            transport.scheduleSave(recordIDs: recordIDs)
        }
        do {
            try await transport.fetchChangesNow()
            guard options.enabled else { return }
            metadataStore.performBatch {
                metadataStore.hasCompletedInitialSync = true
                metadataStore.recordSuccessfulSync(at: nowProvider(), device: deviceName)
            }
            state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
            appendHistory(.upload, "已将本机数据全量覆盖同步至 iCloud")
        } catch {
            guard options.enabled else { return }
            handleSyncOperationError(error)
        }
    }

    /// Resets local engine sync token and re-pulls all records from iCloud without wiping local profiles.
    func redownloadFromCloud() async {
        guard options.enabled else { return }
        guard !isSyncOperationInFlight else { return }
        isSyncOperationInFlight = true
        defer { finishSyncOperation() }

        state = .syncing
        lastErrorDetail = nil
        pendingLockedRecords.removeAll()
        await transport.resetLocalState()
        guard options.enabled else { return }
        metadataStore.resetCloudState(preserveTombstones: false)
        await transport.start()
        guard options.enabled else { return }
        do {
            try await transport.fetchChangesNow()
            guard options.enabled else { return }
            metadataStore.performBatch {
                metadataStore.hasCompletedInitialSync = true
                if state != .needsPassphrase {
                    metadataStore.recordSuccessfulSync(at: nowProvider(), device: nil)
                }
            }
            if state != .needsPassphrase {
                state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
            }
            appendHistory(.download, "已从 iCloud 重新全量拉取数据")
        } catch {
            guard options.enabled else { return }
            handleSyncOperationError(error)
        }
    }

    func applyPendingRemoteUpdate() async {
        guard pendingRemoteUpdate != nil else { return }
        pendingRemoteUpdate = nil
        do {
            try await host?.reloadActiveConfigurationForSync()
            appendHistory(.system, "已手动热重载云端更新的活动配置")
        } catch {
            lastErrorDetail = error.localizedDescription
            state = .error("热重载失败：\(error.localizedDescription)")
        }
    }

    func dismissPendingRemoteUpdate() {
        pendingRemoteUpdate = nil
    }

    func resolveConflict(id: UUID) {
        metadataStore.resolveConflict(id: id)
        conflicts = metadataStore.conflicts
    }

    func dismissConflictBannerForSession() {
        bannerDismissedForSession = true
    }

    func clearResolvedConflicts() {
        metadataStore.clearResolvedConflicts()
        conflicts = metadataStore.conflicts
    }

    // MARK: - Local Change Hooks (Debounced + Hash Deduplicated)

    func notifyLocalChange(_ event: ProfileLibraryChangeEvent) {
        guard options.enabled, event.origin == .local, !isApplyingRemoteChanges else { return }
        guard let host, host.isLibraryLoaded else { return }

        let now = nowProvider()
        var queuedAny = false

        if options.syncProfiles {
            for profileID in event.changedProfileIDs {
                guard let profile = host.currentLibrary.profiles.first(where: { $0.id == profileID }),
                      profile.resolvedEngine == .clash,
                      let yaml = host.loadYAMLForSync(profile: profile),
                      let hash = computeProfileHash(profile: profile, yaml: yaml) else {
                    continue
                }
                let recordName = CloudSyncConstants.RecordName.profile(profileID)
                if metadataStore.lastSyncedHash(for: recordName) == hash {
                    continue
                }
                metadataStore.clearTombstone(for: profileID)
                metadataStore.markPendingLocalChange(for: recordName, at: now)
                debouncedRecordIDs.insert(recordName)
                queuedAny = true
            }

            for deletedID in event.deletedProfileIDs {
                let recordName = CloudSyncConstants.RecordName.profile(deletedID)
                metadataStore.recordTombstone(for: deletedID, deletedAt: now)
                metadataStore.markPendingLocalChange(for: recordName, at: now)
                debouncedRecordIDs.insert(recordName)
                queuedAny = true
            }
        }

        if event.overridesChanged && options.syncOverrides {
            if let hash = computeOverridesHash(host.currentLibrary.overrides),
               metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.globalOverrides) != hash {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.globalOverrides, at: now)
                debouncedRecordIDs.insert(CloudSyncConstants.RecordName.globalOverrides)
                queuedAny = true
            }
        }

        if event.selectionsChanged && options.syncGroupSelections {
            if let hash = computeGroupSelectionsHash(library: host.currentLibrary),
               metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.groupSelections) != hash {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.groupSelections, at: now)
                debouncedRecordIDs.insert(CloudSyncConstants.RecordName.groupSelections)
                queuedAny = true
            }
        }

        if event.preferencesChanged && options.syncPreferences {
            if let hash = computePreferencesHash(),
               metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.preferences) != hash {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.preferences, at: now)
                debouncedRecordIDs.insert(CloudSyncConstants.RecordName.preferences)
                queuedAny = true
            }
        }

        if queuedAny {
            scheduleDebouncedFlush()
        }
    }

    func flushDebouncedChangesNow() async {
        debounceTask?.cancel()
        debounceTask = nil
        guard !debouncedRecordIDs.isEmpty else { return }
        let ids = debouncedRecordIDs.sorted()
        debouncedRecordIDs.removeAll()
        transport.scheduleSave(recordIDs: ids)
    }

    private func scheduleDebouncedFlush() {
        debounceTask?.cancel()
        let interval = debounceInterval
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.flushDebouncedChangesNow()
        }
    }

    // MARK: - CloudSyncTransportDelegate

    func transportDidUpdateEngineState(_ serialization: Data) {
        metadataStore.engineStateSerialization = serialization
    }

    func transportDidChangeAccount(_ change: CloudSyncAccountChange) {
        switch change {
        case .signOut:
            debounceTask?.cancel()
            retryTask?.cancel()
            accountChangeTask?.cancel()
            accountChangeTask = nil
            debouncedRecordIDs.removeAll()
            state = .unavailable(reason: "已退出 iCloud 账号，自动同步已暂停，本地配置已完整保留。")
            appendHistory(.system, "检测到退出 iCloud 账号，已暂停同步并保留本机数据")

        case .switchAccounts:
            debounceTask?.cancel()
            retryTask?.cancel()
            accountChangeTask?.cancel()
            debouncedRecordIDs.removeAll()
            pendingLockedRecords.removeAll()
            metadataStore.resetCloudState(preserveTombstones: false)
            appendHistory(.system, "检测到切换 Apple ID，已重置云端同步状态并保留本机数据")
            if options.enabled {
                // Must be detached so CKSyncEngine's delegate callback TaskLocal is not inherited.
                accountChangeTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.handleDetachedAccountSwitch()
                }
            }

        case .signIn:
            // CKSyncEngine emits `.accountChange(.signIn)` right after `start()`, while
            // `verifyAccountAndSync` is already running; skip spawning a duplicate sync.
            guard options.enabled, !isSyncOperationInFlight else { return }
            accountChangeTask?.cancel()
            // Must be detached so CKSyncEngine's delegate callback TaskLocal is not inherited.
            accountChangeTask = Task.detached(priority: .utility) { [weak self] in
                await self?.handleDetachedAccountSignIn()
            }
        }
    }

    private func handleDetachedAccountSwitch() async {
        guard options.enabled, !Task.isCancelled else { return }
        if isSyncOperationInFlight {
            pendingAccountSwitchSync = true
            return
        }
        await transport.resetLocalState()
        guard options.enabled, !Task.isCancelled else { return }
        await verifyAccountAndSync(isInitialActivation: true)
    }

    private func handleDetachedAccountSignIn() async {
        guard options.enabled, !Task.isCancelled, !isSyncOperationInFlight else { return }
        await verifyAccountAndSync(isInitialActivation: !metadataStore.hasCompletedInitialSync)
    }

    private func finishSyncOperation() {
        isSyncOperationInFlight = false
        if pendingAccountSwitchSync && options.enabled {
            pendingAccountSwitchSync = false
            accountChangeTask = Task.detached(priority: .utility) { [weak self] in
                await self?.handleDetachedAccountSwitch()
            }
        }
    }

    func transportDidReceiveRecords(_ records: [SyncRecordPayload], systemFields: [String: Data]) async {
        guard options.enabled else { return }
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        var activeImpactProfileName: String?
        var activeImpactProfileID: UUID?
        var lastRemoteDevice: String?

        for payload in records {
            let fields = systemFields[payload.recordName]
            do {
                let impact = try await applyIncomingPayload(payload, systemFields: fields)
                if let impact {
                    activeImpactProfileID = impact.profileID
                    activeImpactProfileName = impact.profileName
                }
                lastRemoteDevice = payload.modifiedByDevice
            } catch let error as SyncCryptoError where error == .passphraseRequired || error == .invalidPassphrase {
                pendingLockedRecords[payload.recordName] = (payload, fields)
                state = .needsPassphrase
                lastErrorDetail = error.localizedDescription
            } catch {
                lastErrorDetail = error.localizedDescription
                appendHistory(.system, "处理远端记录失败（\(payload.recordName)）：\(error.localizedDescription)")
            }
        }

        if pendingLockedRecords.isEmpty {
            metadataStore.recordSuccessfulSync(at: nowProvider(), device: lastRemoteDevice)
            if state != .needsPassphrase {
                state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
            }
        }

        if let profileName = activeImpactProfileName, host?.isConnectionActive == true {
            await handleActiveConfigurationRemoteUpdate(
                profileID: activeImpactProfileID,
                profileName: profileName,
                deviceName: lastRemoteDevice
            )
        }
    }

    func transportDidReceiveDeletions(_ recordNames: [String]) async {
        guard options.enabled, options.syncProfiles else { return }
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        for name in recordNames {
            guard let profileID = CloudSyncConstants.RecordName.profileID(from: name) else { continue }
            if metadataStore.hasPendingLocalChange(for: name) {
                continue
            }
            if await host?.applyRemoteProfileDeletion(profileID: profileID) == true {
                appendHistory(.download, "已同步删除云端移除的配置")
            }
            metadataStore.clearRecordMetadata(for: name)
        }
    }

    func transportDidSaveRecord(recordName: String, systemFields: Data?, contentHash: String) {
        metadataStore.performBatch {
            if let systemFields {
                metadataStore.setSystemFields(systemFields, for: recordName)
            }
            if !contentHash.isEmpty {
                metadataStore.setLastSyncedHash(contentHash, for: recordName)
            }
            metadataStore.clearPendingLocalChange(for: recordName)
            metadataStore.recordSuccessfulSync(at: nowProvider(), device: deviceName)
        }
        rateLimitAttempt = 0
        if state != .needsPassphrase {
            state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
        }
    }

    func transportDidDeleteRecord(recordName: String) {
        if let profileID = CloudSyncConstants.RecordName.profileID(from: recordName) {
            metadataStore.clearTombstone(for: profileID)
        }
        metadataStore.clearRecordMetadata(for: recordName)
    }

    func transportDidEncounterServerConflict(
        recordName: String,
        serverRecord: SyncRecordPayload,
        serverSystemFields: Data?
    ) async {
        var fields: [String: Data] = [:]
        if let serverSystemFields {
            fields[recordName] = serverSystemFields
        }
        await transportDidReceiveRecords([serverRecord], systemFields: fields)
    }

    func transportDidFail(recordName: String?, error: CloudSyncTransportError) {
        lastErrorDetail = error.localizedDescription
        switch error {
        case .quotaExceeded:
            retryTask?.cancel()
            state = .unavailable(reason: error.localizedDescription)
            appendHistory(.system, error.localizedDescription)

        case .rateLimited(let retryAfter):
            state = .error(error.localizedDescription)
            scheduleRateLimitBackoff(retryAfter: retryAfter, recordName: recordName)

        case .notAuthenticated:
            state = .unavailable(reason: error.localizedDescription)

        case .networkUnavailable:
            state = .error(error.localizedDescription)

        case .serverRecordChanged, .zoneNotFound:
            break

        case .unknown(let detail):
            state = .error(detail)
        }
    }

    func transportBuildRecord(for recordName: String) async -> (payload: SyncRecordPayload, systemFields: Data?)? {
        guard options.enabled, let host, host.isLibraryLoaded else { return nil }
        let systemFields = metadataStore.systemFields(for: recordName)
        let now = metadataStore.pendingLocalChangeDate(for: recordName) ?? nowProvider()

        if let profileID = CloudSyncConstants.RecordName.profileID(from: recordName) {
            guard options.syncProfiles else { return nil }
            if let deletedAt = metadataStore.tombstoneDate(for: profileID),
               !host.currentLibrary.profiles.contains(where: { $0.id == profileID }) {
                let tombstonePayload = await buildProfileTombstoneRecord(profileID: profileID, deletedAt: deletedAt)
                return tombstonePayload.map { ($0, systemFields) }
            }
            guard let profile = host.currentLibrary.profiles.first(where: { $0.id == profileID }),
                  profile.resolvedEngine == .clash,
                  let yaml = await host.loadYAMLForSyncAsync(profile: profile),
                  let record = try? await buildProfileRecord(profile: profile, yaml: yaml, modifiedAt: now) else {
                return nil
            }
            return (.profile(record), systemFields)
        }

        switch recordName {
        case CloudSyncConstants.RecordName.globalOverrides:
            guard options.syncOverrides,
                  let record = try? await buildGlobalOverridesRecord(host.currentLibrary.overrides, modifiedAt: now) else {
                return nil
            }
            return (.globalOverrides(record), systemFields)

        case CloudSyncConstants.RecordName.groupSelections:
            guard options.syncGroupSelections,
                  let record = try? await buildGroupSelectionsRecord(library: host.currentLibrary, modifiedAt: now) else {
                return nil
            }
            return (.groupSelections(record), systemFields)

        case CloudSyncConstants.RecordName.preferences:
            guard options.syncPreferences,
                  let record = try? await buildPreferencesRecord(modifiedAt: now) else {
                return nil
            }
            return (.preferences(record), systemFields)

        default:
            return nil
        }
    }

    func transportDidBeginSyncActivity() {
        guard options.enabled, state != .needsPassphrase else { return }
        state = .syncing
    }

    func transportDidEndSyncActivity() {
        guard options.enabled else { return }
        if case .syncing = state {
            state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
        }
    }

    // MARK: - Private Verification & Initial Merge

    private func verifyAccountAndSync(isInitialActivation: Bool) async {
        guard options.enabled, !isSyncOperationInFlight else { return }
        isSyncOperationInFlight = true
        defer { finishSyncOperation() }

        state = .checkingAccount
        let account = await transport.accountStatus()
        guard options.enabled else { return }
        guard account == .available else {
            state = .unavailable(reason: account.unavailableReason ?? "iCloud 不可用。")
            return
        }

        if options.encryptionMode == .iCloudKeychain {
            do {
                _ = try await cryptoBox.loadOrCreateMasterKeyAsync()
            } catch {
                guard options.enabled else { return }
                state = .error("无法访问 iCloud 钥匙串密钥：\(error.localizedDescription)")
                return
            }
        } else if options.encryptionMode == .passphrase && !cryptoBox.hasPassphrase() {
            state = .needsPassphrase
        }

        guard options.enabled else { return }
        await transport.start()
        guard options.enabled else { return }

        // Opportunistically purge tombstones older than 30 days.
        let expiredTombstones = metadataStore.pruneExpiredTombstones(now: nowProvider())
        if !expiredTombstones.isEmpty {
            transport.scheduleDelete(recordIDs: expiredTombstones.map(CloudSyncConstants.RecordName.profile))
        }

        if state != .needsPassphrase {
            state = .syncing
        }

        do {
            // Pull remote changes FIRST so initial activation merges cloud data
            // before uploading local records (and never wipes cloud with an empty library).
            try await transport.fetchChangesNow()
            guard options.enabled else { return }
            if isInitialActivation {
                await scheduleInitialMergeUploads()
                guard options.enabled else { return }
                metadataStore.hasCompletedInitialSync = true
                try await transport.fetchChangesNow()
                guard options.enabled else { return }
            }
            if state != .needsPassphrase {
                metadataStore.recordSuccessfulSync(at: nowProvider(), device: nil)
                state = .idle(lastSyncedAt: metadataStore.lastSyncedAt, lastDevice: metadataStore.lastSyncedDevice)
            }
        } catch {
            guard options.enabled else { return }
            handleSyncOperationError(error)
        }
    }

    private func scheduleInitialMergeUploads() async {
        guard let host, host.isLibraryLoaded else { return }
        let now = nowProvider()
        var toUpload: [String] = []
        var profileHashes: [(recordName: String, hash: String)] = []

        if options.syncProfiles {
            let clashProfiles = host.currentLibrary.profiles.filter { $0.resolvedEngine == .clash }
            for profile in clashProfiles {
                let recordName = CloudSyncConstants.RecordName.profile(profile.id)
                guard let yaml = await host.loadYAMLForSyncAsync(profile: profile),
                      let hash = await computeProfileHashAsync(profile: profile, yaml: yaml) else {
                    continue
                }
                profileHashes.append((recordName, hash))
            }
        }

        guard options.enabled else { return }
        metadataStore.performBatch {
            for (recordName, hash) in profileHashes {
                if metadataStore.lastSyncedHash(for: recordName) != hash {
                    metadataStore.markPendingLocalChange(for: recordName, at: now)
                    toUpload.append(recordName)
                }
            }

            if options.syncOverrides,
               let overrides = host.currentLibrary.overrides,
               overrides != .empty,
               let hash = computeOverridesHash(overrides),
               metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.globalOverrides) != hash {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.globalOverrides, at: now)
                toUpload.append(CloudSyncConstants.RecordName.globalOverrides)
            }

            if options.syncGroupSelections,
               let hash = computeGroupSelectionsHash(library: host.currentLibrary),
               metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.groupSelections) != hash {
                metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.groupSelections, at: now)
                toUpload.append(CloudSyncConstants.RecordName.groupSelections)
            }

            if options.syncPreferences {
                let captured = SyncedPreferencesPolicy.capture(from: defaults)
                if !captured.isEmpty,
                   let hash = computePreferencesHash(),
                   metadataStore.lastSyncedHash(for: CloudSyncConstants.RecordName.preferences) != hash {
                    metadataStore.markPendingLocalChange(for: CloudSyncConstants.RecordName.preferences, at: now)
                    toUpload.append(CloudSyncConstants.RecordName.preferences)
                }
            }
        }

        if !toUpload.isEmpty {
            transport.scheduleSave(recordIDs: toUpload)
        }
    }

    private func scheduleAllLocalProfilesForMerge() {
        guard let host, host.isLibraryLoaded else { return }
        let ids = Set(host.currentLibrary.profiles.map(\.id))
        guard !ids.isEmpty else { return }
        notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: ids))
    }

    // MARK: - Incoming Record Application & Conflict Resolution

    private struct ActiveProfileImpact {
        let profileID: UUID?
        let profileName: String
    }

    private func applyIncomingPayload(
        _ payload: SyncRecordPayload,
        systemFields: Data?
    ) async throws -> ActiveProfileImpact? {
        switch payload {
        case .profile(let record):
            return try await applyIncomingProfile(record, systemFields: systemFields)
        case .globalOverrides(let record):
            return try await applyIncomingGlobalOverrides(record, systemFields: systemFields)
        case .groupSelections(let record):
            try await applyIncomingGroupSelections(record, systemFields: systemFields)
            return nil
        case .preferences(let record):
            try await applyIncomingPreferences(record, systemFields: systemFields)
            return nil
        }
    }

    private func applyIncomingProfile(
        _ record: ProfileSyncRecord,
        systemFields: Data?
    ) async throws -> ActiveProfileImpact? {
        guard options.syncProfiles, let host else { return nil }
        let recordName = record.recordName
        if let systemFields {
            metadataStore.setSystemFields(systemFields, for: recordName)
        }

        // 1) Handle soft-delete tombstone
        if let deletedAt = record.deletedAt {
            if nowProvider().timeIntervalSince(deletedAt) >= CloudSyncConstants.tombstoneRetentionInterval {
                _ = await host.applyRemoteProfileDeletion(profileID: record.profileID)
                metadataStore.clearTombstone(for: record.profileID)
                transport.scheduleDelete(recordIDs: [recordName])
                metadataStore.clearRecordMetadata(for: recordName)
                return nil
            }
            metadataStore.recordTombstone(for: record.profileID, deletedAt: deletedAt)
            if let localPending = metadataStore.pendingLocalChangeDate(for: recordName),
               localPending > deletedAt,
               host.currentLibrary.profiles.contains(where: { $0.id == record.profileID }) {
                // Local device edited after the deletion; re-upload local version.
                metadataStore.clearTombstone(for: record.profileID)
                transport.scheduleSave(recordIDs: [recordName])
                return nil
            }
            let removed = await host.applyRemoteProfileDeletion(profileID: record.profileID)
            metadataStore.clearPendingLocalChange(for: recordName)
            metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
            if removed {
                appendHistory(.download, "已同步删除配置（来自 \(record.modifiedByDevice)）", deviceName: record.modifiedByDevice)
            }
            return nil
        }

        // 2) Tombstone guard: block stale offline devices from resurrecting a deleted profile.
        if let tombstoneDate = metadataStore.tombstoneDate(for: record.profileID),
           record.modifiedAt <= tombstoneDate {
            metadataStore.markPendingLocalChange(for: recordName, at: tombstoneDate)
            transport.scheduleSave(recordIDs: [recordName])
            appendHistory(.system, "已拦截旧设备对已删配置的复活写入", deviceName: record.modifiedByDevice)
            return nil
        }

        // 3) Decrypt metadata & YAML off the main actor
        let metadataData = try await cryptoBox.openAsync(record.encryptedMetadata, expectedMode: record.encryptionMode)
        let remoteMeta = try JSONDecoder().decode(SyncProfileMetadata.self, from: metadataData)
        guard let assetData = record.yamlAssetData else {
            throw SyncCryptoError.corruptedData
        }
        let yamlData = try await cryptoBox.openAsync(assetData, expectedMode: record.encryptionMode)
        guard let remoteYAML = String(data: yamlData, encoding: .utf8), !remoteYAML.isEmpty else {
            throw SyncCryptoError.corruptedData
        }

        // 4) Compare against local profile
        let localProfile = host.currentLibrary.profiles.first(where: { $0.id == record.profileID })
        let localYAML: String? = if let localProfile {
            await host.loadYAMLForSyncAsync(profile: localProfile)
        } else {
            nil
        }
        let localHash: String? = if let localProfile, let localYAML {
            await computeProfileHashAsync(profile: localProfile, yaml: localYAML)
        } else {
            nil
        }

        // Same content hash -> update metadata only, zero disk rewrite / zero hot reload.
        if let localHash, localHash == record.contentHash {
            metadataStore.performBatch {
                metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
                metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
                metadataStore.clearPendingLocalChange(for: recordName)
            }
            return nil
        }

        let hasLocalConflict: Bool = {
            guard localProfile != nil else { return false }
            if metadataStore.hasPendingLocalChange(for: recordName) {
                return true
            }
            // Initial merge: both sides already had different content for the same UUID.
            if !metadataStore.hasCompletedInitialSync && metadataStore.lastSyncedHash(for: recordName) == nil {
                return true
            }
            return false
        }()

        if hasLocalConflict, let localProfile, let localYAML {
            let localModified = metadataStore.pendingLocalChangeDate(for: recordName)
                ?? metadataStore.lastModifiedDate(for: recordName)
                ?? Date.distantPast
            let localMeta = SyncProfileMetadata(from: localProfile)

            if record.modifiedAt >= localModified {
                // Remote wins primary; save local as conflict copy.
                let copyName = conflictCopyName(base: localProfile.name, device: deviceName)
                let copyProfile = try await host.createConflictCopyProfile(
                    metadata: localMeta,
                    yaml: localYAML,
                    conflictName: copyName
                )
                let applied = try await host.applyRemoteProfile(
                    metadata: remoteMeta,
                    yaml: remoteYAML,
                    preserveLocalSelections: !options.syncGroupSelections
                )
                metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
                metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
                metadataStore.clearPendingLocalChange(for: recordName)

                let conflictItem = SyncConflictItem(
                    entityKind: .profile,
                    entityID: record.profileID.uuidString,
                    title: remoteMeta.name,
                    localDevice: deviceName,
                    remoteDevice: record.modifiedByDevice,
                    conflictCopyProfileID: copyProfile.id,
                    conflictCopyName: copyProfile.name,
                    summary: "「\(remoteMeta.name)」在 \(deviceName) 与 \(record.modifiedByDevice) 上同时被修改，已保留云端较新版本并将本机版本另存为「\(copyProfile.name)」。",
                    occurredAt: nowProvider()
                )
                recordConflict(conflictItem)
                return host.activeRunningProfileID == applied.id
                    ? ActiveProfileImpact(profileID: applied.id, profileName: applied.name)
                    : nil
            } else {
                // Local wins primary; save remote as conflict copy and re-upload local.
                let copyName = conflictCopyName(base: remoteMeta.name, device: record.modifiedByDevice)
                let copyProfile = try await host.createConflictCopyProfile(
                    metadata: remoteMeta,
                    yaml: remoteYAML,
                    conflictName: copyName
                )
                transport.scheduleSave(recordIDs: [recordName])

                let conflictItem = SyncConflictItem(
                    entityKind: .profile,
                    entityID: record.profileID.uuidString,
                    title: localProfile.name,
                    localDevice: deviceName,
                    remoteDevice: record.modifiedByDevice,
                    conflictCopyProfileID: copyProfile.id,
                    conflictCopyName: copyProfile.name,
                    summary: "「\(localProfile.name)」在 \(deviceName) 与 \(record.modifiedByDevice) 上同时被修改，已保留本机较新版本并将远端版本另存为「\(copyProfile.name)」。",
                    occurredAt: nowProvider()
                )
                recordConflict(conflictItem)
                return nil
            }
        }

        // Non-conflicting remote add/update.
        let applied = try await host.applyRemoteProfile(
            metadata: remoteMeta,
            yaml: remoteYAML,
            preserveLocalSelections: !options.syncGroupSelections
        )
        metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
        metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
        metadataStore.clearPendingLocalChange(for: recordName)
        appendHistory(
            .download,
            localProfile == nil ? "已从 iCloud 同步新配置「\(applied.name)」" : "已从 iCloud 更新配置「\(applied.name)」",
            deviceName: record.modifiedByDevice
        )
        return host.activeRunningProfileID == applied.id
            ? ActiveProfileImpact(profileID: applied.id, profileName: applied.name)
            : nil
    }

    private func applyIncomingGlobalOverrides(
        _ record: GlobalOverridesSyncRecord,
        systemFields: Data?
    ) async throws -> ActiveProfileImpact? {
        guard options.syncOverrides, let host else { return nil }
        let recordName = record.recordName
        if let systemFields {
            metadataStore.setSystemFields(systemFields, for: recordName)
        }

        let plain = try await cryptoBox.openAsync(record.encryptedPayload, expectedMode: record.encryptionMode)
        let remoteOverrides = try JSONDecoder().decode(ConfigurationOverrides.self, from: plain)
        let normalizedRemote: ConfigurationOverrides? = remoteOverrides == .empty ? nil : remoteOverrides
        let localOverrides = host.currentLibrary.overrides
        let localHash = computeOverridesHash(localOverrides)

        if localHash == record.contentHash {
            metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
            metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
            metadataStore.clearPendingLocalChange(for: recordName)
            return nil
        }

        if metadataStore.hasPendingLocalChange(for: recordName) {
            let localDate = metadataStore.pendingLocalChangeDate(for: recordName) ?? Date.distantPast
            let merged = Self.mergeOverrides(
                local: localOverrides ?? .empty,
                localDate: localDate,
                remote: remoteOverrides,
                remoteDate: record.modifiedAt
            )
            let normalizedMerged: ConfigurationOverrides? = merged == .empty ? nil : merged
            try await host.applyRemoteGlobalOverrides(normalizedMerged)

            let mergedHash = computeOverridesHash(normalizedMerged)
            if mergedHash != record.contentHash {
                metadataStore.markPendingLocalChange(for: recordName, at: max(localDate, record.modifiedAt))
                transport.scheduleSave(recordIDs: [recordName])
            } else {
                metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
                metadataStore.clearPendingLocalChange(for: recordName)
            }
            let conflictItem = SyncConflictItem(
                entityKind: .globalOverrides,
                entityID: recordName,
                title: "全局覆写",
                localDevice: deviceName,
                remoteDevice: record.modifiedByDevice,
                summary: "全局覆写在 \(deviceName) 与 \(record.modifiedByDevice) 上同时修改，已按字段与最新修改时间自动合并。",
                occurredAt: nowProvider(),
                resolved: true
            )
            recordConflict(conflictItem)
        } else {
            try await host.applyRemoteGlobalOverrides(normalizedRemote)
            metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
            metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
            appendHistory(.download, "已从 iCloud 更新全局覆写", deviceName: record.modifiedByDevice)
        }

        if let activeID = host.activeRunningProfileID,
           let activeName = host.currentLibrary.profiles.first(where: { $0.id == activeID })?.name {
            return ActiveProfileImpact(profileID: activeID, profileName: activeName)
        }
        return nil
    }

    private func applyIncomingGroupSelections(
        _ record: GroupSelectionsSyncRecord,
        systemFields: Data?
    ) async throws {
        guard options.syncGroupSelections, let host else { return }
        let recordName = record.recordName
        if let systemFields {
            metadataStore.setSystemFields(systemFields, for: recordName)
        }

        let plain = try await cryptoBox.openAsync(record.encryptedSelections, expectedMode: record.encryptionMode)
        let decoded = try JSONDecoder().decode(GroupSelectionsPayload.self, from: plain)

        if let localHash = computeGroupSelectionsHash(library: host.currentLibrary),
           localHash == record.contentHash {
            metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
            metadataStore.clearPendingLocalChange(for: recordName)
            return
        }

        if let localDate = metadataStore.pendingLocalChangeDate(for: recordName),
           localDate > record.modifiedAt {
            transport.scheduleSave(recordIDs: [recordName])
            return
        }

        var selectionsByUUID: [UUID: [String: String]] = [:]
        for (rawID, mapping) in decoded.selectionsByProfile {
            if let uuid = UUID(uuidString: rawID) {
                selectionsByUUID[uuid] = mapping
            }
        }
        try await host.applyRemoteGroupSelections(
            selectedProfileID: record.selectedProfileID,
            trafficMode: record.trafficMode,
            selections: selectionsByUUID
        )
        metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
        metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
        metadataStore.clearPendingLocalChange(for: recordName)
        appendHistory(.download, "已从 iCloud 同步策略组选中节点", deviceName: record.modifiedByDevice)
    }

    private func applyIncomingPreferences(
        _ record: PreferencesSyncRecord,
        systemFields: Data?
    ) async throws {
        guard options.syncPreferences else { return }
        let recordName = record.recordName
        if let systemFields {
            metadataStore.setSystemFields(systemFields, for: recordName)
        }

        let plain = try await cryptoBox.openAsync(record.encryptedPayload, expectedMode: record.encryptionMode)
        let remoteValues = try SyncedPreferencesPolicy.decode(from: plain)
        let localValues = SyncedPreferencesPolicy.capture(from: defaults)
        let localHash = try SyncCryptoBox.sha256Hex(SyncedPreferencesPolicy.canonicalData(for: localValues))

        if localHash == record.contentHash {
            metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
            metadataStore.clearPendingLocalChange(for: recordName)
            return
        }

        let merged: [String: SyncedPreferenceValue.Value]
        if let localDate = metadataStore.pendingLocalChangeDate(for: recordName) {
            if record.modifiedAt >= localDate {
                merged = localValues.merging(remoteValues) { _, remote in remote }
            } else {
                merged = remoteValues.merging(localValues) { _, local in local }
            }
            SyncedPreferencesPolicy.apply(merged, to: defaults)
            let mergedHash = try SyncCryptoBox.sha256Hex(SyncedPreferencesPolicy.canonicalData(for: merged))
            if mergedHash != record.contentHash {
                metadataStore.markPendingLocalChange(for: recordName, at: max(localDate, record.modifiedAt))
                transport.scheduleSave(recordIDs: [recordName])
            } else {
                metadataStore.setLastSyncedHash(record.contentHash, for: recordName)
                metadataStore.clearPendingLocalChange(for: recordName)
            }
            appendHistory(.conflict, "偏好设置已按最新时间自动合并", deviceName: record.modifiedByDevice)
        } else {
            SyncedPreferencesPolicy.apply(remoteValues, to: defaults)
            let appliedHash = try SyncCryptoBox.sha256Hex(
                SyncedPreferencesPolicy.canonicalData(for: SyncedPreferencesPolicy.capture(from: defaults))
            )
            metadataStore.setLastSyncedHash(appliedHash, for: recordName)
            metadataStore.setLastModifiedDate(record.modifiedAt, for: recordName)
            appendHistory(.download, "已从 iCloud 更新外观与通用偏好", deviceName: record.modifiedByDevice)
        }
    }

    private func handleActiveConfigurationRemoteUpdate(
        profileID: UUID?,
        profileName: String,
        deviceName: String?
    ) async {
        if options.autoReloadOnRemoteChange {
            do {
                try await host?.reloadActiveConfigurationForSync()
                pendingRemoteUpdate = nil
                appendHistory(.system, "活动配置「\(profileName)」已自动无断网热重载", deviceName: deviceName)
            } catch {
                pendingRemoteUpdate = CloudSyncRemoteUpdateBanner(
                    profileID: profileID,
                    profileName: profileName,
                    deviceName: deviceName,
                    updatedAt: nowProvider(),
                    message: "配置「\(profileName)」已从 iCloud 更新，自动热重载失败，点击重试应用。"
                )
            }
        } else {
            let sourceSuffix = deviceName.map { "（来自 \($0)）" } ?? ""
            pendingRemoteUpdate = CloudSyncRemoteUpdateBanner(
                profileID: profileID,
                profileName: profileName,
                deviceName: deviceName,
                updatedAt: nowProvider(),
                message: "配置「\(profileName)」已从 iCloud 更新\(sourceSuffix)，点击应用。"
            )
        }
    }

    // MARK: - Record Builders & Canonical Hashing

    private func buildProfileRecord(profile: Profile, yaml: String, modifiedAt: Date) async throws -> ProfileSyncRecord {
        let meta = SyncProfileMetadata(from: profile)
        let metaData = try canonicalJSON(meta)
        let yamlData = Data(yaml.utf8)
        let mode = options.encryptionMode
        let hash = await SyncCryptoBox.sha256HexAsync(parts: [metaData, yamlData])
        let encryptedMeta = try await cryptoBox.sealAsync(metaData, mode: mode, compress: false)
        let encryptedYAML = try await cryptoBox.sealAsync(yamlData, mode: mode, compress: true)
        return ProfileSyncRecord(
            profileID: profile.id,
            encryptionMode: mode,
            encryptedMetadata: encryptedMeta,
            yamlAssetData: encryptedYAML,
            contentHash: hash,
            modifiedAt: modifiedAt,
            modifiedByDevice: deviceName,
            deletedAt: nil
        )
    }

    private func buildProfileTombstoneRecord(profileID: UUID, deletedAt: Date) async -> SyncRecordPayload? {
        let placeholder = Data("{\"deleted\":true}".utf8)
        let mode = options.encryptionMode
        let encrypted = (try? await cryptoBox.sealAsync(placeholder, mode: mode, compress: false)) ?? placeholder
        let hash = SyncCryptoBox.sha256Hex(Data("tombstone:\(profileID.uuidString):\(Int(deletedAt.timeIntervalSince1970))".utf8))
        return .profile(ProfileSyncRecord(
            profileID: profileID,
            encryptionMode: mode,
            encryptedMetadata: encrypted,
            yamlAssetData: nil,
            contentHash: hash,
            modifiedAt: deletedAt,
            modifiedByDevice: deviceName,
            deletedAt: deletedAt
        ))
    }

    private func buildGlobalOverridesRecord(
        _ overrides: ConfigurationOverrides?,
        modifiedAt: Date
    ) async throws -> GlobalOverridesSyncRecord {
        let data = try canonicalJSON(overrides ?? .empty)
        let mode = options.encryptionMode
        let hash = await SyncCryptoBox.sha256HexAsync(data)
        let encrypted = try await cryptoBox.sealAsync(data, mode: mode, compress: false)
        return GlobalOverridesSyncRecord(
            encryptionMode: mode,
            encryptedPayload: encrypted,
            contentHash: hash,
            modifiedAt: modifiedAt,
            modifiedByDevice: deviceName
        )
    }

    private func buildGroupSelectionsRecord(
        library: ProfileLibrary,
        modifiedAt: Date
    ) async throws -> GroupSelectionsSyncRecord {
        var map: [String: [String: String]] = [:]
        for profile in library.profiles {
            let selections = profile.groupSelections
            if !selections.isEmpty {
                map[profile.id.uuidString] = selections
            }
        }
        let payload = GroupSelectionsPayload(selectionsByProfile: map)
        let data = try canonicalJSON(payload)
        let selectedBytes = Data((library.selectedProfileID?.uuidString ?? "").utf8)
        let modeBytes = Data(library.trafficMode.rawValue.utf8)
        let mode = options.encryptionMode
        let hash = await SyncCryptoBox.sha256HexAsync(parts: [selectedBytes, modeBytes, data])
        let encrypted = try await cryptoBox.sealAsync(data, mode: mode, compress: false)
        return GroupSelectionsSyncRecord(
            encryptionMode: mode,
            selectedProfileID: library.selectedProfileID,
            trafficMode: library.trafficMode,
            encryptedSelections: encrypted,
            contentHash: hash,
            modifiedAt: modifiedAt,
            modifiedByDevice: deviceName
        )
    }

    private func buildPreferencesRecord(modifiedAt: Date) async throws -> PreferencesSyncRecord {
        let captured = SyncedPreferencesPolicy.capture(from: defaults)
        let data = try SyncedPreferencesPolicy.canonicalData(for: captured)
        let mode = options.encryptionMode
        let hash = await SyncCryptoBox.sha256HexAsync(data)
        let encrypted = try await cryptoBox.sealAsync(data, mode: mode, compress: false)
        return PreferencesSyncRecord(
            encryptionMode: mode,
            encryptedPayload: encrypted,
            contentHash: hash,
            modifiedAt: modifiedAt,
            modifiedByDevice: deviceName
        )
    }

    func computeProfileHash(profile: Profile, yaml: String) -> String? {
        guard let metaData = try? canonicalJSON(SyncProfileMetadata(from: profile)) else { return nil }
        return SyncCryptoBox.sha256Hex(parts: [metaData, Data(yaml.utf8)])
    }

    func computeProfileHashAsync(profile: Profile, yaml: String) async -> String? {
        guard let metaData = try? canonicalJSON(SyncProfileMetadata(from: profile)) else { return nil }
        return await SyncCryptoBox.sha256HexAsync(parts: [metaData, Data(yaml.utf8)])
    }

    func computeOverridesHash(_ overrides: ConfigurationOverrides?) -> String? {
        guard let data = try? canonicalJSON(overrides ?? .empty) else { return nil }
        return SyncCryptoBox.sha256Hex(data)
    }

    func computeGroupSelectionsHash(library: ProfileLibrary) -> String? {
        var map: [String: [String: String]] = [:]
        for profile in library.profiles {
            let selections = profile.groupSelections
            if !selections.isEmpty {
                map[profile.id.uuidString] = selections
            }
        }
        guard let data = try? canonicalJSON(GroupSelectionsPayload(selectionsByProfile: map)) else { return nil }
        let selectedBytes = Data((library.selectedProfileID?.uuidString ?? "").utf8)
        let modeBytes = Data(library.trafficMode.rawValue.utf8)
        return SyncCryptoBox.sha256Hex(parts: [selectedBytes, modeBytes, data])
    }

    func computePreferencesHash() -> String? {
        let captured = SyncedPreferencesPolicy.capture(from: defaults)
        guard let data = try? SyncedPreferencesPolicy.canonicalData(for: captured) else { return nil }
        return SyncCryptoBox.sha256Hex(data)
    }

    // MARK: - Merge & Conflict Helpers

    static func mergeOverrides(
        local: ConfigurationOverrides,
        localDate: Date,
        remote: ConfigurationOverrides,
        remoteDate: Date
    ) -> ConfigurationOverrides {
        let remoteIsNewer = remoteDate >= localDate

        func pick<T: Equatable>(_ a: T?, _ b: T?) -> T? {
            if a == b { return a }
            if a == nil { return b }
            if b == nil { return a }
            return remoteIsNewer ? b : a
        }

        func mergeRules(_ a: [String], _ b: [String]) -> [String] {
            if a == b { return a }
            if a.isEmpty { return b }
            if b.isEmpty { return a }
            let primary = remoteIsNewer ? b : a
            let secondary = remoteIsNewer ? a : b
            var seen = Set(primary)
            var result = primary
            for rule in secondary where seen.insert(rule).inserted {
                result.append(rule)
            }
            return result
        }

        let mergedHosts: [String: String]? = {
            switch (local.hosts, remote.hosts) {
            case (nil, nil): return nil
            case (let lhs?, nil): return lhs
            case (nil, let rhs?): return rhs
            case (let lhs?, let rhs?):
                return lhs.merging(rhs) { old, new in remoteIsNewer ? new : old }
            }
        }()

        return ConfigurationOverrides(
            dnsMode: pick(local.dnsMode, remote.dnsMode),
            nameservers: pick(local.nameservers, remote.nameservers),
            fallback: pick(local.fallback, remote.fallback),
            proxyServerNameservers: pick(local.proxyServerNameservers, remote.proxyServerNameservers),
            fakeIPFilter: pick(local.fakeIPFilter, remote.fakeIPFilter),
            dnsRespectRules: pick(local.dnsRespectRules, remote.dnsRespectRules),
            dnsIPv6: pick(local.dnsIPv6, remote.dnsIPv6),
            hosts: mergedHosts,
            logLevel: pick(local.logLevel, remote.logLevel),
            sniffer: pick(local.sniffer, remote.sniffer),
            ntp: pick(local.ntp, remote.ntp),
            prependRules: mergeRules(local.prependRules, remote.prependRules),
            appendRules: mergeRules(local.appendRules, remote.appendRules)
        )
    }

    private func conflictCopyName(base: String, device: String) -> String {
        let cleanedDevice = device.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanedDevice.isEmpty ? "其他设备" : cleanedDevice
        let candidate = "\(base) (冲突 · \(label))"
        return String(candidate.prefix(80))
    }

    private func recordConflict(_ item: SyncConflictItem) {
        metadataStore.appendConflict(item)
        conflicts = metadataStore.conflicts
        bannerDismissedForSession = false
        appendHistory(.conflict, item.summary, deviceName: item.remoteDevice)
    }

    private func appendHistory(
        _ direction: SyncHistoryEntry.Direction,
        _ summary: String,
        deviceName: String? = nil
    ) {
        metadataStore.appendHistory(SyncHistoryEntry(
            timestamp: nowProvider(),
            direction: direction,
            summary: summary,
            deviceName: deviceName
        ))
        history = metadataStore.history
    }

    private func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    private func handleSyncOperationError(_ error: Error) {
        if let transportError = error as? CloudSyncTransportError {
            transportDidFail(recordName: nil, error: transportError)
            return
        }
        lastErrorDetail = error.localizedDescription
        state = .error(error.localizedDescription)
    }

    private func scheduleRateLimitBackoff(retryAfter: TimeInterval, recordName: String?) {
        retryTask?.cancel()
        rateLimitAttempt += 1
        let exponential = min(300.0, pow(2.0, Double(min(rateLimitAttempt, 6))))
        let delay = max(retryAfter, exponential)
        // Must be detached so CKSyncEngine's delegate callback TaskLocal is not inherited.
        retryTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.performRateLimitRetry(recordName: recordName)
        }
    }

    private func performRateLimitRetry(recordName: String?) async {
        guard !Task.isCancelled, options.enabled else { return }
        if let recordName {
            transport.scheduleSave(recordIDs: [recordName])
        }
        try? await transport.fetchChangesNow()
    }

    private func installDefaultsObserver() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.options.enabled, self.options.syncPreferences, !self.isApplyingRemoteChanges else {
                    return
                }
                self.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, preferencesChanged: true))
            }
        }
    }

    private func removeDefaultsObserver() {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
            self.defaultsObserver = nil
        }
    }
}
