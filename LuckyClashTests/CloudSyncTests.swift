import Foundation
import NetworkExtension
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

// MARK: - In-Memory Cloud Sync Test Doubles

/// Simulates a shared CloudKit Private Database zone in memory across multiple devices.
@MainActor
private final class InMemoryCloudServer {
    var records: [String: (payload: SyncRecordPayload, systemFields: Data)] = [:]
    var deletedRecordNames: Set<String> = []
    var accountStatus: CloudSyncAccountStatus = .available
    var nextSaveError: CloudSyncTransportError?

    func put(_ payload: SyncRecordPayload) -> Data {
        let tag = Data(UUID().uuidString.utf8)
        records[payload.recordName] = (payload, tag)
        deletedRecordNames.remove(payload.recordName)
        return tag
    }

    func delete(_ recordName: String) {
        records.removeValue(forKey: recordName)
        deletedRecordNames.insert(recordName)
    }
}

@MainActor
private final class InMemoryCloudSyncTransport: CloudSyncTransport {
    enum DelegateContext {
        @TaskLocal static var inDelegateCallback = false
    }

    let server: InMemoryCloudServer
    private weak var delegate: (any CloudSyncTransportDelegate)?
    private(set) var started = false
    private(set) var scheduleSaveBatches: [[String]] = []
    private(set) var scheduleDeleteBatches: [[String]] = []
    private(set) var pendingSaveIDs: [String] = []
    private(set) var pendingDeleteIDs: [String] = []
    private(set) var fetchChangesCallCount = 0
    private(set) var sawDelegateReentrancy = false
    var emitSignInOnStart = false

    init(server: InMemoryCloudServer? = nil) {
        self.server = server ?? InMemoryCloudServer()
    }

    func setDelegate(_ delegate: (any CloudSyncTransportDelegate)?) {
        self.delegate = delegate
    }

    func accountStatus() async -> CloudSyncAccountStatus {
        server.accountStatus
    }

    func start() async {
        started = true
        if emitSignInOnStart {
            DelegateContext.$inDelegateCallback.withValue(true) {
                delegate?.transportDidChangeAccount(.signIn)
            }
        }
    }

    func stop() async {
        started = false
    }

    func scheduleSave(recordIDs: [String]) {
        guard !recordIDs.isEmpty else { return }
        scheduleSaveBatches.append(recordIDs)
        for id in recordIDs where !pendingSaveIDs.contains(id) {
            pendingSaveIDs.append(id)
        }
    }

    func scheduleDelete(recordIDs: [String]) {
        guard !recordIDs.isEmpty else { return }
        scheduleDeleteBatches.append(recordIDs)
        for id in recordIDs where !pendingDeleteIDs.contains(id) {
            pendingDeleteIDs.append(id)
        }
    }

    func fetchChangesNow() async throws {
        if DelegateContext.inDelegateCallback {
            sawDelegateReentrancy = true
        }
        fetchChangesCallCount += 1
        delegate?.transportDidBeginSyncActivity()
        defer { delegate?.transportDidEndSyncActivity() }

        // 1. Pull remote records from shared server
        let payloads = server.records.values.map(\.payload)
        var fields: [String: Data] = [:]
        for (name, entry) in server.records {
            fields[name] = entry.systemFields
        }
        if !payloads.isEmpty {
            await delegate?.transportDidReceiveRecords(payloads, systemFields: fields)
        }
        if !server.deletedRecordNames.isEmpty {
            await delegate?.transportDidReceiveDeletions(Array(server.deletedRecordNames))
        }

        // 2. Push pending local saves
        if let error = server.nextSaveError {
            server.nextSaveError = nil
            delegate?.transportDidFail(recordName: pendingSaveIDs.first, error: error)
            throw error
        }

        let toSave = pendingSaveIDs
        pendingSaveIDs.removeAll()
        for name in toSave {
            guard let built = await delegate?.transportBuildRecord(for: name) else { continue }
            let tag = server.put(built.payload)
            delegate?.transportDidSaveRecord(
                recordName: name,
                systemFields: tag,
                contentHash: built.payload.contentHash
            )
        }

        // 3. Push pending physical deletes
        let toDelete = pendingDeleteIDs
        pendingDeleteIDs.removeAll()
        for name in toDelete {
            server.delete(name)
            delegate?.transportDidDeleteRecord(recordName: name)
        }
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async {
        try? await fetchChangesNow()
    }

    func resetLocalState() async {
        if DelegateContext.inDelegateCallback {
            sawDelegateReentrancy = true
        }
        pendingSaveIDs.removeAll()
        pendingDeleteIDs.removeAll()
    }

    func simulateAccountChange(_ change: CloudSyncAccountChange) {
        DelegateContext.$inDelegateCallback.withValue(true) {
            delegate?.transportDidChangeAccount(change)
        }
    }

    func simulateRateLimit(retryAfter: TimeInterval, recordName: String? = nil) {
        DelegateContext.$inDelegateCallback.withValue(true) {
            delegate?.transportDidFail(recordName: recordName, error: .rateLimited(retryAfter: retryAfter))
        }
    }
}

/// Pure in-memory host conforming to `CloudSyncLibraryHost` for deterministic unit tests.
@MainActor
private final class MockSyncLibraryHost: CloudSyncLibraryHost {
    var currentLibrary = ProfileLibrary()
    var isLibraryLoaded = true
    var isConnectionActive = false
    var activeRunningProfileID: UUID?
    var yamlByProfileID: [UUID: String] = [:]
    var hotReloadCount = 0
    var appliedOrigins: [ChangeOrigin] = []

    func seedProfile(
        id: UUID = UUID(),
        name: String,
        yaml: String,
        selectedGroup: String? = "Proxy",
        selectedMember: String? = "NodeA"
    ) -> Profile {
        let node = Profile.Node(id: UUID(), name: selectedMember ?? "NodeA", endpoint: "1.1.1.1:443", type: "ss")
        let group = ClashImportGroup(name: selectedGroup ?? "Proxy", type: "select", members: [node.name, "NodeB"])
        var profile = Profile(
            id: id,
            name: name,
            nodes: [node],
            selectedNodeID: node.id,
            sourceURL: URL(string: "https://example.com/sub?token=secret"),
            rules: nil,
            engine: .clash,
            clashRevision: UUID(),
            clashGroup: group.name,
            clashGroups: [group],
            subscription: Profile.Subscription(),
            autoUpdate: true
        )
        if let selectedGroup, let selectedMember {
            profile.clashSelections = [selectedGroup: selectedMember]
        }
        yamlByProfileID[id] = yaml
        if let idx = currentLibrary.profiles.firstIndex(where: { $0.id == id }) {
            currentLibrary.profiles[idx] = profile
        } else {
            currentLibrary.profiles.append(profile)
        }
        if currentLibrary.selectedProfileID == nil {
            currentLibrary.selectedProfileID = id
        }
        return profile
    }

    func loadYAMLForSync(profile: Profile) -> String? {
        yamlByProfileID[profile.id]
    }

    func applyRemoteProfile(
        metadata: SyncProfileMetadata,
        yaml: String,
        preserveLocalSelections: Bool
    ) async throws -> Profile {
        appliedOrigins.append(.remoteSync)
        let existing = currentLibrary.profiles.first(where: { $0.id == metadata.profileID })
        let nodeName = (preserveLocalSelections ? existing?.selectedNode?.name : nil)
            ?? metadata.selectedNodeName ?? "NodeA"
        let node = Profile.Node(id: UUID(), name: nodeName, endpoint: "1.1.1.1:443", type: "ss")
        let group = ClashImportGroup(name: metadata.clashGroup ?? "Proxy", type: "select", members: [nodeName, "NodeA", "NodeB"])
        var profile = Profile(
            id: metadata.profileID,
            name: metadata.name,
            nodes: [node],
            selectedNodeID: node.id,
            sourceURL: metadata.sourceURL,
            rules: nil,
            engine: .clash,
            clashRevision: UUID(),
            clashGroup: group.name,
            clashGroups: [group],
            subscription: metadata.subscription,
            autoUpdate: metadata.autoUpdate ?? true,
            clashSelectedMember: metadata.clashSelectedMember
        )
        profile.overrides = metadata.overrides
        profile.customRecipe = metadata.customRecipe
        if preserveLocalSelections, let existing {
            profile.clashSelections = existing.clashSelections
        }
        yamlByProfileID[profile.id] = yaml
        if let idx = currentLibrary.profiles.firstIndex(where: { $0.id == profile.id }) {
            currentLibrary.profiles[idx] = profile
        } else {
            currentLibrary.profiles.append(profile)
            if currentLibrary.selectedProfileID == nil {
                currentLibrary.selectedProfileID = profile.id
            }
        }
        return profile
    }

    func createConflictCopyProfile(
        metadata: SyncProfileMetadata,
        yaml: String,
        conflictName: String
    ) async throws -> Profile {
        var copyMeta = metadata
        copyMeta.profileID = UUID()
        copyMeta.name = conflictName
        return try await applyRemoteProfile(
            metadata: copyMeta,
            yaml: yaml,
            preserveLocalSelections: false
        )
    }

    func applyRemoteProfileDeletion(profileID: UUID) async -> Bool {
        guard !isConnectionActive || activeRunningProfileID != profileID else { return false }
        let before = currentLibrary.profiles.count
        currentLibrary.profiles.removeAll { $0.id == profileID }
        yamlByProfileID.removeValue(forKey: profileID)
        if currentLibrary.selectedProfileID == profileID {
            currentLibrary.selectedProfileID = currentLibrary.profiles.first?.id
        }
        return currentLibrary.profiles.count < before
    }

    func applyRemoteGlobalOverrides(_ overrides: ConfigurationOverrides?) async throws {
        appliedOrigins.append(.remoteSync)
        currentLibrary.overrides = (overrides == .empty) ? nil : overrides
    }

    func applyRemoteGroupSelections(
        selectedProfileID: UUID?,
        trafficMode: TrafficMode,
        selections: [UUID: [String: String]]
    ) async throws {
        appliedOrigins.append(.remoteSync)
        currentLibrary.mode = trafficMode
        if let selectedProfileID, currentLibrary.profiles.contains(where: { $0.id == selectedProfileID }) {
            currentLibrary.selectedProfileID = selectedProfileID
        }
        for idx in currentLibrary.profiles.indices {
            let id = currentLibrary.profiles[idx].id
            if let map = selections[id] {
                currentLibrary.profiles[idx].clashSelections = map
            }
        }
    }

    func reloadActiveConfigurationForSync() async throws {
        hotReloadCount += 1
    }
}

@MainActor
private func makeTempStore() -> (SyncMetadataStore, URL) {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "CloudSyncTest-\(UUID().uuidString).json")
    return (SyncMetadataStore(fileURL: url), url)
}

// MARK: - 1. SyncCryptoBoxTests

struct SyncCryptoBoxTests {
    @Test func keychainModeEncryptsAndDecryptsAcrossDevicesSharingKeychain() throws {
        let sharedKeyStore = InMemorySyncKeyStore()
        let deviceA = SyncCryptoBox(keyStore: sharedKeyStore)
        let deviceB = SyncCryptoBox(keyStore: sharedKeyStore)

        let plaintext = Data("proxies:\n  - name: Tokyo\n    type: ss\n    password: secret-token\n".utf8)
        let sealed1 = try deviceA.seal(plaintext, mode: .iCloudKeychain, compress: true)
        let sealed2 = try deviceA.seal(plaintext, mode: .iCloudKeychain, compress: true)

        #expect(sealed1 != sealed2) // Random AES-GCM nonce every time
        #expect(try deviceB.open(sealed1, expectedMode: .iCloudKeychain) == plaintext)
        #expect(try deviceB.open(sealed2, expectedMode: .iCloudKeychain) == plaintext)
    }

    @Test func passphraseModeAuthenticatesAndRejectsWrongOrTamperedData() throws {
        let storeA = InMemorySyncKeyStore()
        let storeB = InMemorySyncKeyStore()
        let boxA = SyncCryptoBox(keyStore: storeA)
        let boxB = SyncCryptoBox(keyStore: storeB)

        try boxA.savePassphrase("correct-horse-battery-staple")
        let plaintext = Data("https://sub.example.com/api?token=ultra-secret".utf8)
        let sealed = try boxA.seal(plaintext, mode: .passphrase, compress: false)

        // Device B without passphrase gets passphraseRequired
        #expect(throws: SyncCryptoError.passphraseRequired) {
            try boxB.open(sealed, expectedMode: .passphrase)
        }

        // Wrong passphrase rejected
        #expect(throws: SyncCryptoError.invalidPassphrase) {
            try boxB.open(sealed, expectedMode: .passphrase, passphraseOverride: "wrong-passphrase")
        }

        // Correct passphrase decrypts
        #expect(try boxB.open(sealed, expectedMode: .passphrase, passphraseOverride: "correct-horse-battery-staple") == plaintext)

        // Tampered ciphertext rejected
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0xFF
        #expect(throws: SyncCryptoError.invalidPassphrase) {
            try boxB.open(tampered, expectedMode: .passphrase, passphraseOverride: "correct-horse-battery-staple")
        }
    }

    @Test func lzfseCompressionReduces500KBYAMLBelow120KBAndRoundTrips() throws {
        let box = SyncCryptoBox(keyStore: InMemorySyncKeyStore())
        // Build a realistic ~500 KB Clash YAML document
        var lines: [String] = ["mixed-port: 7890", "proxies:"]
        for i in 0..<2400 {
            lines.append("  - { name: \"HK-Node-\(i)\", type: vmess, server: node-\(i).example.com, port: 443, uuid: 12345678-1234-1234-1234-1234567890ab, alterId: 0, cipher: auto, tls: true }")
        }
        lines.append("rules:")
        for i in 0..<2000 {
            lines.append("  - DOMAIN-SUFFIX,service-\(i).example.org,PROXY")
        }
        let yamlData = Data(lines.joined(separator: "\n").utf8)
        #expect(yamlData.count > 450_000)

        let sealed = try box.seal(yamlData, mode: .iCloudKeychain, compress: true)
        #expect(sealed.count < 120 * 1024)
        let restored = try box.open(sealed, expectedMode: .iCloudKeychain)
        #expect(restored == yamlData)
    }

    @Test func noneModeRoundTrips() throws {
        let box = SyncCryptoBox(keyStore: InMemorySyncKeyStore())
        let data = Data("plain-mode-content".utf8)
        let sealed = try box.seal(data, mode: SyncEncryptionMode.none, compress: false)
        #expect(try box.open(sealed, expectedMode: SyncEncryptionMode.none) == data)
    }
}

// MARK: - 2. CloudSyncDiffTests

@Suite(.serialized)
struct CloudSyncDiffTests {
    @Test @MainActor func identicalContentHashSuppressesRedundantUpload() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        let (store, storeURL) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let host = MockSyncLibraryHost()
        let profile = host.seedProfile(name: "Main", yaml: "proxies: []\n")

        let service = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "MacBook Pro",
            debounceInterval: .milliseconds(20)
        )
        service.attachHost(host)
        await service.setEnabled(true)

        let batchesAfterInitial = transport.scheduleSaveBatches.count
        #expect(batchesAfterInitial >= 1)

        // Notify local change with identical content -> must be suppressed
        service.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: [profile.id]))
        try await Task.sleep(for: .milliseconds(60))
        #expect(transport.scheduleSaveBatches.count == batchesAfterInitial)
    }

    @Test @MainActor func remoteSyncOriginNeverTriggersUploadLoop() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        let (store, storeURL) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let host = MockSyncLibraryHost()
        let profile = host.seedProfile(name: "Main", yaml: "proxies: []\n")

        let service = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone 16 Pro",
            debounceInterval: .milliseconds(20)
        )
        service.attachHost(host)
        await service.setEnabled(true)

        let batchesBefore = transport.scheduleSaveBatches.count

        // Change content locally, but mark origin = .remoteSync -> must NOT upload
        host.yamlByProfileID[profile.id] = "proxies:\n  - name: RemoteAdded\n"
        service.notifyLocalChange(ProfileLibraryChangeEvent(
            origin: .remoteSync,
            changedProfileIDs: [profile.id],
            overridesChanged: true,
            preferencesChanged: true
        ))
        try await Task.sleep(for: .milliseconds(60))
        #expect(transport.scheduleSaveBatches.count == batchesBefore)
    }
}

// MARK: - 3. CloudSyncConflictTests

@Suite(.serialized)
struct CloudSyncConflictTests {
    @Test @MainActor func initialMergePreservesDistinctProfilesAcrossDevicesAndEmptyDeviceNeverWipesCloud() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()

        // Device A (iPhone) has Profile A
        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let profileA = hostA.seedProfile(name: "Profile A", yaml: "proxies:\n  - name: A\n")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(20)
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        // Device B (Mac) has Profile B and enables sync later
        let transportB = InMemoryCloudSyncTransport(server: server)
        let (storeB, urlB) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlB) }
        let hostB = MockSyncLibraryHost()
        let profileB = hostB.seedProfile(name: "Profile B", yaml: "proxies:\n  - name: B\n")
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(20)
        )
        syncB.attachHost(hostB)
        await syncB.setEnabled(true)

        // Device B must now have both A and B
        #expect(Set(hostB.currentLibrary.profiles.map(\.id)) == Set([profileA.id, profileB.id]))

        // Device A syncs again and gets Profile B
        await syncA.syncNow()
        #expect(Set(hostA.currentLibrary.profiles.map(\.id)) == Set([profileA.id, profileB.id]))

        // Device C starts completely EMPTY and enables sync -> gets A + B, never deletes cloud!
        let transportC = InMemoryCloudSyncTransport(server: server)
        let (storeC, urlC) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlC) }
        let hostC = MockSyncLibraryHost()
        let syncC = CloudSyncService(
            transport: transportC,
            metadataStore: storeC,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPad",
            debounceInterval: .milliseconds(20)
        )
        syncC.attachHost(hostC)
        await syncC.setEnabled(true)

        #expect(Set(hostC.currentLibrary.profiles.map(\.id)) == Set([profileA.id, profileB.id]))
        #expect(server.records.count >= 2)
    }

    @Test @MainActor func concurrentProfileEditCreatesConflictCopyWithDeviceName() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var clockA = t0
        var clockB = t0

        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let sharedID = UUID()
        _ = hostA.seedProfile(id: sharedID, name: "主力订阅", yaml: "proxies:\n  - name: V1\n")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone 16 Pro",
            debounceInterval: .milliseconds(10),
            nowProvider: { clockA }
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        let transportB = InMemoryCloudSyncTransport(server: server)
        let (storeB, urlB) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlB) }
        let hostB = MockSyncLibraryHost()
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "MacBook Pro",
            debounceInterval: .milliseconds(10),
            nowProvider: { clockB }
        )
        syncB.attachHost(hostB)
        await syncB.setEnabled(true)
        #expect(hostB.currentLibrary.profiles.count == 1)

        // Both devices edit offline simultaneously; Device B edits later (t0 + 120s) and uploads first
        clockA = t0.addingTimeInterval(60)
        hostA.yamlByProfileID[sharedID] = "proxies:\n  - name: iPhoneEdit\n"
        syncA.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: [sharedID]))

        clockB = t0.addingTimeInterval(120)
        hostB.yamlByProfileID[sharedID] = "proxies:\n  - name: MacEdit\n"
        syncB.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: [sharedID]))
        await syncB.syncNow()

        // Device A comes back online and syncs -> Mac (newer) wins primary, iPhone edit becomes conflict copy
        await syncA.syncNow()

        #expect(hostA.currentLibrary.profiles.count == 2)
        #expect(hostA.yamlByProfileID[sharedID] == "proxies:\n  - name: MacEdit\n")
        let conflictCopy = hostA.currentLibrary.profiles.first { $0.id != sharedID }
        #expect(conflictCopy != nil)
        #expect(conflictCopy?.name.contains("冲突") == true)
        #expect(conflictCopy?.name.contains("iPhone 16 Pro") == true)
        #expect(hostA.yamlByProfileID[conflictCopy!.id] == "proxies:\n  - name: iPhoneEdit\n")
        #expect(syncA.unresolvedConflicts.count == 1)
    }

    @Test @MainActor func overridesConflictMergesFieldsAndLWW() async throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        var local = ConfigurationOverrides()
        local.dnsMode = .fakeIP
        local.sniffer = true
        local.logLevel = "info"
        local.prependRules = ["DOMAIN,local.example.com,DIRECT"]

        var remote = ConfigurationOverrides()
        remote.dnsMode = .redirHost // conflicts with local; remote is newer -> wins
        remote.ntp = true           // only set on remote -> kept
        remote.prependRules = ["DOMAIN,remote.example.com,PROXY"]

        let merged = CloudSyncService.mergeOverrides(
            local: local,
            localDate: t1,
            remote: remote,
            remoteDate: t2
        )

        #expect(merged.dnsMode == .redirHost)
        #expect(merged.sniffer == true)
        #expect(merged.ntp == true)
        #expect(merged.logLevel == "info")
        #expect(merged.prependRules == ["DOMAIN,remote.example.com,PROXY", "DOMAIN,local.example.com,DIRECT"])
    }

    @Test @MainActor func tombstonePreventsStaleResurrectionAndPrunesAfter30Days() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let profile = hostA.seedProfile(name: "Ephemeral", yaml: "proxies:\n  - name: N1\n")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10),
            nowProvider: { now }
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        // Capture the older record before deletion (simulating a stale offline device)
        let staleRecord = try #require(server.records[CloudSyncConstants.RecordName.profile(profile.id)]?.payload)

        // Delete profile on Device A at t + 60s
        now = now.addingTimeInterval(60)
        hostA.currentLibrary.profiles.removeAll { $0.id == profile.id }
        hostA.yamlByProfileID.removeValue(forKey: profile.id)
        syncA.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, deletedProfileIDs: [profile.id]))
        await syncA.syncNow()

        // Stale offline device attempts to deliver the older pre-deletion record -> must be blocked!
        await syncA.transportDidReceiveRecords([staleRecord], systemFields: [:])
        #expect(hostA.currentLibrary.profiles.isEmpty)

        // Advance clock by 31 days -> tombstone expires and gets scheduled for physical deletion
        now = now.addingTimeInterval(31 * 24 * 3600)
        await syncA.syncNow()
        let expiredCheck = storeA.tombstoneDate(for: profile.id)
        #expect(expiredCheck == nil)
        #expect(transportA.scheduleDeleteBatches.flatMap { $0 }.contains(CloudSyncConstants.RecordName.profile(profile.id)))
    }

    @Test @MainActor func groupSelectionsStayIndependentWhenDisabledAndSyncWhenEnabled() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()

        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let sharedID = UUID()
        _ = hostA.seedProfile(id: sharedID, name: "Shared", yaml: "proxies: []\n", selectedGroup: "Proxy", selectedMember: "Japan")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        let transportB = InMemoryCloudSyncTransport(server: server)
        let (storeB, urlB) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlB) }
        let hostB = MockSyncLibraryHost()
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(10)
        )
        syncB.attachHost(hostB)
        await syncB.setEnabled(true)

        // Default: syncGroupSelections is false -> Mac picks Japan, iPhone picks Singapore independently
        #expect(syncA.options.syncGroupSelections == false)
        hostB.currentLibrary.profiles[0].clashSelections = ["Proxy": "Singapore"]
        syncB.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, selectionsChanged: true))
        await syncB.syncNow()
        await syncA.syncNow()

        #expect(hostA.currentLibrary.profiles[0].clashSelections?["Proxy"] == "Japan")
        #expect(hostB.currentLibrary.profiles[0].clashSelections?["Proxy"] == "Singapore")

        // Turn ON syncGroupSelections on both devices -> selections now sync
        await syncA.updateOptions { $0.syncGroupSelections = true }
        await syncB.updateOptions { $0.syncGroupSelections = true }
        hostA.currentLibrary.profiles[0].clashSelections = ["Proxy": "Japan"]
        syncA.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, selectionsChanged: true))
        await syncA.syncNow()
        await syncB.syncNow()

        #expect(hostB.currentLibrary.profiles[0].clashSelections?["Proxy"] == "Japan")
    }

    @Test @MainActor func accountSignOutPreservesLocalProfilesAndSwitchResetsState() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        let (store, url) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let host = MockSyncLibraryHost()
        let profile = host.seedProfile(name: "KeepMe", yaml: "proxies: []\n")

        let sync = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        sync.attachHost(host)
        await sync.setEnabled(true)
        #expect(store.lastSyncedHash(for: CloudSyncConstants.RecordName.profile(profile.id)) != nil)

        // Simulate signing out of iCloud -> paused, local profile intact
        transport.simulateAccountChange(.signOut)
        if case .unavailable = sync.state {
            // expected
        } else {
            Issue.record("Expected unavailable state on signOut, got \(sync.state)")
        }
        #expect(host.currentLibrary.profiles.count == 1)
        #expect(host.currentLibrary.profiles[0].id == profile.id)

        // Simulate switching Apple ID -> resets cloud state/changeTag, preserves local profile
        transport.simulateAccountChange(.switchAccounts)
        #expect(host.currentLibrary.profiles.count == 1)
        #expect(store.systemFields(for: CloudSyncConstants.RecordName.profile(profile.id)) == nil)
    }

    @Test @MainActor func passphraseUnlockFlowDecryptsLockedRemoteRecords() async throws {
        let server = InMemoryCloudServer()

        // Device A uses custom passphrase encryption
        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let profileA = hostA.seedProfile(name: "SecretSub", yaml: "proxies:\n  - name: SecretNode\n")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        syncA.attachHost(hostA)
        try await syncA.switchEncryptionMode(to: .passphrase, passphrase: "my-strong-sync-pass")
        await syncA.setEnabled(true)

        // Device B has no passphrase -> enters .needsPassphrase
        let transportB = InMemoryCloudSyncTransport(server: server)
        let (storeB, urlB) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlB) }
        let hostB = MockSyncLibraryHost()
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(10)
        )
        syncB.attachHost(hostB)
        await syncB.setEnabled(true)

        #expect(syncB.state == .needsPassphrase)
        #expect(hostB.currentLibrary.profiles.isEmpty)

        // Wrong passphrase throws
        await #expect(throws: SyncCryptoError.invalidPassphrase) {
            try await syncB.unlock(passphrase: "wrong-password")
        }
        #expect(syncB.state == .needsPassphrase)

        // Correct passphrase unlocks and imports the profile
        try await syncB.unlock(passphrase: "my-strong-sync-pass")
        #expect(hostB.currentLibrary.profiles.map(\.id) == [profileA.id])
        #expect(hostB.yamlByProfileID[profileA.id] == "proxies:\n  - name: SecretNode\n")
    }
}

// MARK: - 4. CloudSyncFilterTests

struct CloudSyncFilterTests {
    @Test func preferencesStrictlyExcludeDeviceLocalBlacklistKeys() throws {
        let defaults = InMemoryDefaults()

        // Allowed portable preferences
        defaults.set(true, forKey: "hideOutboundIP")
        defaults.set(true, forKey: "nodeGridLayout")
        defaults.set("dark", forKey: AppAppearance.modeKey)
        defaults.set("FF5500", forKey: AppAppearance.accentKey)
        defaults.set(5000, forKey: ClashDelayRequest.timeoutKey)
        defaults.set("https://cp.cloudflare.com/generate_204", forKey: "latencyTestURL")
        defaults.set("clash", forKey: RemoteImport.userAgentModeKey)
        defaults.set(true, forKey: RemoteImport.verifyCertificateKey)
        defaults.set("default", forKey: ClashGeodata.geoIPSourceKey)

        // Forbidden device-local preferences
        defaults.set(7899, forKey: TunnelNetworkOptions.macProxyPort)
        defaults.set(true, forKey: TunnelNetworkOptions.macTunEnabled)
        defaults.set(true, forKey: TunnelNetworkOptions.macSystemProxyEnabled)
        defaults.set("localhost", forKey: TunnelNetworkOptions.macSystemProxyBypass)
        defaults.set(1400, forKey: TunnelNetworkOptions.mtu)
        defaults.set(true, forKey: TunnelNetworkOptions.includeAllNetworks)
        defaults.set(true, forKey: TunnelNetworkOptions.onDemand)
        defaults.set("HomeWiFi", forKey: TunnelNetworkOptions.excludedSSIDs)
        defaults.set("secret-mcp-bearer-token", forKey: "aiControlToken")
        defaults.set("private-ca-pem", forKey: "mitmCAPrivateKey")
        defaults.set(true, forKey: "menuBarShowSpeed")

        let captured = SyncedPreferencesPolicy.capture(from: defaults)

        // Portable keys present
        #expect(captured["hideOutboundIP"] == .bool(true))
        #expect(captured[AppAppearance.modeKey] == .string("dark"))
        #expect(captured[ClashDelayRequest.timeoutKey] == .int(5000))

        // Blacklisted keys strictly absent
        #expect(captured[TunnelNetworkOptions.macProxyPort] == nil)
        #expect(captured[TunnelNetworkOptions.macTunEnabled] == nil)
        #expect(captured[TunnelNetworkOptions.macSystemProxyEnabled] == nil)
        #expect(captured[TunnelNetworkOptions.mtu] == nil)
        #expect(captured[TunnelNetworkOptions.includeAllNetworks] == nil)
        #expect(captured[TunnelNetworkOptions.onDemand] == nil)
        #expect(captured[TunnelNetworkOptions.excludedSSIDs] == nil)
        #expect(captured["aiControlToken"] == nil)
        #expect(captured["mitmCAPrivateKey"] == nil)
        #expect(captured["menuBarShowSpeed"] == nil)

        // Even if a malicious/rogue remote payload injects blacklisted keys, decode & apply drop them
        let rawInjected = [
            SyncedPreferenceValue(key: AppAppearance.modeKey, value: .string("light")),
            SyncedPreferenceValue(key: TunnelNetworkOptions.macProxyPort, value: .int(9999)),
            SyncedPreferenceValue(key: "aiControlToken", value: .string("stolen")),
            SyncedPreferenceValue(key: "mitmCAPrivateKey", value: .string("injected"))
        ]
        let encoded = try JSONEncoder().encode(rawInjected)
        let decoded = try SyncedPreferencesPolicy.decode(from: encoded)
        #expect(Set(decoded.keys) == Set([AppAppearance.modeKey]))

        let targetDefaults = InMemoryDefaults()
        SyncedPreferencesPolicy.apply(decoded, to: targetDefaults)
        #expect(targetDefaults.string(forKey: AppAppearance.modeKey) == "light")
        #expect(targetDefaults.object(forKey: TunnelNetworkOptions.macProxyPort) == nil)
        #expect(targetDefaults.object(forKey: "aiControlToken") == nil)
        #expect(targetDefaults.object(forKey: "mitmCAPrivateKey") == nil)
    }
}

// MARK: - 5. CloudSyncDebounceTests

@Suite(.serialized)
struct CloudSyncDebounceTests {
    @Test @MainActor func tenRapidOverrideEditsCoalesceIntoSingleUploadSchedule() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        let (store, url) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let host = MockSyncLibraryHost()

        let sync = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(80)
        )
        sync.attachHost(host)
        await sync.setEnabled(true)

        let baselineCount = transport.scheduleSaveBatches.count

        // Trigger 10 rapid distinct edits within the debounce window
        for i in 1...10 {
            var overrides = ConfigurationOverrides()
            overrides.prependRules = ["DOMAIN,rule-\(i).example.com,DIRECT"]
            host.currentLibrary.overrides = overrides
            sync.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, overridesChanged: true))
            try await Task.sleep(for: .milliseconds(10))
        }

        // Wait past the debounce window
        try await Task.sleep(for: .milliseconds(150))

        let newBatches = transport.scheduleSaveBatches.count - baselineCount
        #expect(newBatches == 1)
        #expect(transport.scheduleSaveBatches.last == [CloudSyncConstants.RecordName.globalOverrides])
    }
}

// MARK: - 6. CloudSyncHotReloadTests

@Suite(.serialized)
struct CloudSyncHotReloadTests {
    @Test @MainActor func activeProfileRemoteUpdateAutoReloadsWhenEnabledAndShowsBannerWhenDisabled() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()

        // Device A (Mac) uploads initial profile
        let transportA = InMemoryCloudSyncTransport(server: server)
        let (storeA, urlA) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlA) }
        let hostA = MockSyncLibraryHost()
        let profileID = UUID()
        _ = hostA.seedProfile(id: profileID, name: "ActiveSub", yaml: "proxies:\n  - name: V1\n")
        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        // Device B (iPhone) syncs and has VPN actively connected on `profileID`
        let transportB = InMemoryCloudSyncTransport(server: server)
        let (storeB, urlB) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: urlB) }
        let hostB = MockSyncLibraryHost()
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(10)
        )
        syncB.attachHost(hostB)
        await syncB.setEnabled(true)

        hostB.isConnectionActive = true
        hostB.activeRunningProfileID = profileID

        // Case 1: autoReloadOnRemoteChange == true -> triggers hot reload immediately
        #expect(syncB.options.autoReloadOnRemoteChange == true)
        hostA.yamlByProfileID[profileID] = "proxies:\n  - name: V2\nrules:\n  - DOMAIN,direct.example.com,DIRECT\n"
        syncA.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: [profileID]))
        await syncA.syncNow()

        await syncB.syncNow()
        #expect(hostB.hotReloadCount == 1)
        #expect(syncB.pendingRemoteUpdate == nil)

        // Case 2: autoReloadOnRemoteChange == false -> publishes banner without auto reload
        await syncB.updateOptions { $0.autoReloadOnRemoteChange = false }
        hostA.yamlByProfileID[profileID] = "proxies:\n  - name: V3\nrules:\n  - DOMAIN,direct2.example.com,DIRECT\n"
        syncA.notifyLocalChange(ProfileLibraryChangeEvent(origin: .local, changedProfileIDs: [profileID]))
        await syncA.syncNow()

        await syncB.syncNow()
        #expect(hostB.hotReloadCount == 1) // unchanged
        #expect(syncB.pendingRemoteUpdate != nil)
        #expect(syncB.pendingRemoteUpdate?.profileID == profileID)

        // User taps "立即应用" on banner -> triggers reload and clears banner
        await syncB.applyPendingRemoteUpdate()
        #expect(hostB.hotReloadCount == 2)
        #expect(syncB.pendingRemoteUpdate == nil)
    }

    @Test @MainActor func quotaExceededReportsClearChineseReason() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        let (store, url) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let host = MockSyncLibraryHost()
        _ = host.seedProfile(name: "Large", yaml: "proxies: []\n")

        let sync = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        sync.attachHost(host)
        server.nextSaveError = .quotaExceeded
        await sync.setEnabled(true)

        if case .unavailable(let reason) = sync.state {
            #expect(reason.contains("iCloud 存储空间不足"))
        } else {
            Issue.record("Expected unavailable state for quotaExceeded, got \(sync.state)")
        }
    }

    @Test @MainActor func prototypeVPNHostEndToEndProfileAndOverridesSync() async throws {
        let server = InMemoryCloudServer()
        let sharedKeyStore = InMemorySyncKeyStore()
        let (storeA, urlA) = makeTempStore()
        let (storeB, urlB) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        let transportA = InMemoryCloudSyncTransport(server: server)
        let hostA = MockSyncLibraryHost()
        let profileID = UUID()
        let validYAML = """
        mixed-port: 7890
        proxies:
          - name: TestHK
            type: ss
            server: 198.51.100.1
            port: 8388
            cipher: aes-256-gcm
            password: test-password
        proxy-groups:
          - name: Proxy
            type: select
            proxies:
              - TestHK
              - DIRECT
        rules:
          - MATCH,Proxy
        """
        _ = hostA.seedProfile(id: profileID, name: "VPNHostSub", yaml: validYAML, selectedGroup: "Proxy", selectedMember: "TestHK")
        var globalOverrides = ConfigurationOverrides()
        globalOverrides.sniffer = true
        globalOverrides.prependRules = ["DOMAIN,sync-test.example.com,DIRECT"]
        hostA.currentLibrary.overrides = globalOverrides

        let syncA = CloudSyncService(
            transport: transportA,
            metadataStore: storeA,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "Mac",
            debounceInterval: .milliseconds(10)
        )
        syncA.attachHost(hostA)
        await syncA.setEnabled(true)

        // Real PrototypeVPN instance with an isolated Profiles.json receives remote profile & overrides
        let isolatedDir = FileManager.default.temporaryDirectory
            .appending(path: "CloudSyncProfiles-\(UUID().uuidString)", directoryHint: .isDirectory)
        let isolatedLibraryURL = isolatedDir.appending(path: "Profiles.json")
        defer { try? FileManager.default.removeItem(at: isolatedDir) }
        let transportB = InMemoryCloudSyncTransport(server: server)
        let syncB = CloudSyncService(
            transport: transportB,
            metadataStore: storeB,
            cryptoBox: SyncCryptoBox(keyStore: sharedKeyStore),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(10)
        )
        let vpn = PrototypeVPN(
            tunnel: StubSyncTunnelController(),
            cloudSync: syncB,
            libraryFileURL: isolatedLibraryURL
        )
        await vpn.refresh()
        defer {
            for profile in vpn.library.profiles {
                if let rev = profile.clashRevision { ClashTunnelStore.remove(revision: rev) }
                if let eff = profile.effectiveRevision { ClashTunnelStore.remove(revision: eff) }
            }
        }

        var reloadTriggered = false
        vpn.syncHotReloadOverride = { reloadTriggered = true }

        await syncB.setEnabled(true)

        let syncedProfile = vpn.library.profiles.first { $0.id == profileID }
        #expect(syncedProfile != nil)
        #expect(syncedProfile?.name == "VPNHostSub")
        #expect(vpn.library.overrides?.sniffer == true)
        #expect(vpn.library.overrides?.prependRules == ["DOMAIN,sync-test.example.com,DIRECT"])

        // Directly verify PrototypeVPN's hot reload hook
        try await vpn.reloadActiveConfigurationForSync()
        #expect(reloadTriggered == true)
    }

    @Test @MainActor func delegateCallbacksNeverReenterSyncEngineInSameTaskLocalContext() async throws {
        let server = InMemoryCloudServer()
        let transport = InMemoryCloudSyncTransport(server: server)
        transport.emitSignInOnStart = true
        let (store, url) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: url) }
        let host = MockSyncLibraryHost()
        _ = host.seedProfile(name: "Main", yaml: "proxies: []\n")

        let sync = CloudSyncService(
            transport: transport,
            metadataStore: store,
            cryptoBox: SyncCryptoBox(keyStore: InMemorySyncKeyStore()),
            defaults: InMemoryDefaults(),
            deviceName: "iPhone",
            debounceInterval: .milliseconds(10)
        )
        sync.attachHost(host)

        // 1) Enabling sync triggers start() which emits `.accountChange(.signIn)` synchronously
        //    under a simulated CKSyncEngine delegate callback TaskLocal. Must not re-enter or duplicate sync.
        await sync.setEnabled(true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.sawDelegateReentrancy == false)
        #expect(transport.fetchChangesCallCount == 2) // initial pull + initial merge push only

        // 2) Account signOut -> signIn from delegate callback must run detached (no inherited TaskLocal)
        transport.simulateAccountChange(.signOut)
        let beforeSignIn = transport.fetchChangesCallCount
        transport.simulateAccountChange(.signIn)
        try await Task.sleep(for: .milliseconds(80))
        #expect(transport.fetchChangesCallCount > beforeSignIn)
        #expect(transport.sawDelegateReentrancy == false)

        // 3) Account switch from delegate callback must run detached (no inherited TaskLocal)
        let beforeSwitch = transport.fetchChangesCallCount
        transport.simulateAccountChange(.switchAccounts)
        try await Task.sleep(for: .milliseconds(80))
        #expect(transport.fetchChangesCallCount > beforeSwitch)
        #expect(transport.sawDelegateReentrancy == false)

        // 4) Rate-limit backoff scheduled inside delegate callback must run detached
        let beforeRetry = transport.fetchChangesCallCount
        transport.simulateRateLimit(retryAfter: 0.01)
        // Exponential backoff minimum is 2^1 = 2s, wait only if fast; verify no immediate re-entrancy
        #expect(transport.sawDelegateReentrancy == false)
        #expect(transport.fetchChangesCallCount == beforeRetry)
        await sync.setEnabled(false)
    }
}

@MainActor
private final class StubSyncTunnelController: TunnelController {
    func prepare() async throws {}
    func load() async throws -> NETunnelProviderManager? { nil }
    func save(_ manager: NETunnelProviderManager) async throws {}
    func start(_ session: NETunnelProviderSession) throws {}
    func stop(_ connection: NEVPNConnection) {}
}
