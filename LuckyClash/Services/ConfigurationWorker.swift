import Foundation

/// Whole-document configuration work. These documents reach 8 MB, so parsing,
/// composing and disk access must not run on the main actor.
///
/// The targets enable `NonisolatedNonsendingByDefault`: a plain `nonisolated`
/// async function runs on its caller's actor, so `@concurrent` is required.
nonisolated enum ConfigurationWorker {
    @concurrent static func read(_ url: URL, upTo count: Int) async throws -> Data {
        let securityScoped = url.startAccessingSecurityScopedResource()
        defer { if securityScoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: count) ?? Data()
    }

    @concurrent static func parse(_ data: Data) async throws -> ImportedConfiguration {
        try ClashImport.parse(data)
    }

    @concurrent static func load(profileID: UUID, revision: UUID) async throws -> String {
        try ClashTunnelStore.load(profileID: profileID, revision: revision)
    }

    @concurrent static func load(profileID: UUID, revision: UUID, mode: TrafficMode) async throws -> String {
        ClashModeOverride.apply(mode, to: try ClashTunnelStore.load(profileID: profileID, revision: revision))
    }

    @concurrent static func save(_ text: String, profileID: UUID, revision: UUID) async throws {
        try ClashTunnelStore.save(text, profileID: profileID, revision: revision)
    }

    @concurrent static func compose(
        profileID: UUID,
        revision: UUID,
        global: ConfigurationOverrides,
        profile: ConfigurationOverrides,
        mode: TrafficMode,
        moduleRules: [String] = []
    ) async throws -> String {
        let raw = try ClashTunnelStore.load(profileID: profileID, revision: revision)
        return ClashModeOverride.apply(
            mode,
            to: try ClashOverridePipeline.compose(raw, global: global, profile: profile, moduleRules: moduleRules)
        )
    }

    /// Writes the overridden document under a new revision and returns it.
    @concurrent static func stageEffective(
        profileID: UUID,
        revision: UUID,
        global: ConfigurationOverrides,
        profile: ConfigurationOverrides,
        moduleRules: [String] = []
    ) async throws -> UUID {
        let raw = try ClashTunnelStore.load(profileID: profileID, revision: revision)
        let text = try ClashOverridePipeline.compose(raw, global: global, profile: profile, moduleRules: moduleRules)
        let effective = UUID()
        try ClashTunnelStore.save(text, profileID: profileID, revision: effective)
        return effective
    }

    @concurrent static func geodataRequirements(for yaml: String) async -> [ClashGeodata.Requirement] {
        ClashGeodata.requirements(for: yaml)
    }
}
