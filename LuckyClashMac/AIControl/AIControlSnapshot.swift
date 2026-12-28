import Foundation
import NetworkExtension

nonisolated struct AIControlSnapshot: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let triggerTool: String
    let summary: String
    let wasConnected: Bool
    let mode: TrafficMode
    let selectedProfileID: UUID?
    let groupSelections: [UUID: [String: String]]
    let globalOverrides: ConfigurationOverrides?
    let profileOverrides: [UUID: ConfigurationOverrides]
    let profileHadOverrides: [UUID: Bool]

    @MainActor
    static func capture(vpn: PrototypeVPN, triggerTool: String, summary: String) -> Self {
        var selections: [UUID: [String: String]] = [:]
        var overridesMap: [UUID: ConfigurationOverrides] = [:]
        var hadOverridesMap: [UUID: Bool] = [:]
        for profile in vpn.library.profiles {
            selections[profile.id] = profile.groupSelections
            if let overrides = profile.overrides {
                overridesMap[profile.id] = overrides
                hadOverridesMap[profile.id] = true
            } else {
                hadOverridesMap[profile.id] = false
            }
        }
        return Self(
            id: UUID(),
            createdAt: .now,
            triggerTool: triggerTool,
            summary: summary,
            wasConnected: vpn.status == .connected || vpn.isActive,
            mode: vpn.library.trafficMode,
            selectedProfileID: vpn.library.selectedProfileID,
            groupSelections: selections,
            globalOverrides: vpn.library.overrides,
            profileOverrides: overridesMap,
            profileHadOverrides: hadOverridesMap
        )
    }
}
