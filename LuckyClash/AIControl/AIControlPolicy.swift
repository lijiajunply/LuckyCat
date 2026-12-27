import Foundation
import Observation

@Observable
@MainActor
final class AIControlPolicy {
    private enum Keys {
        static let mcpEnabled = "aiControl.mcpEnabled"
        static let allowRuntimeAuto = "aiControl.allowRuntimeWithoutConfirmation"
        static let strictRedaction = "aiControl.strictRedaction"
        static let disabledTools = "aiControl.disabledTools"
    }

    @ObservationIgnored private let defaults: UserDefaults

    var isMCPEnabled: Bool {
        didSet { defaults.set(isMCPEnabled, forKey: Keys.mcpEnabled) }
    }

    var allowRuntimeWithoutConfirmation: Bool {
        didSet { defaults.set(allowRuntimeWithoutConfirmation, forKey: Keys.allowRuntimeAuto) }
    }

    var strictRedaction: Bool {
        didSet { defaults.set(strictRedaction, forKey: Keys.strictRedaction) }
    }

    var disabledTools: Set<String> {
        didSet { defaults.set(Array(disabledTools).sorted(), forKey: Keys.disabledTools) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isMCPEnabled = defaults.bool(forKey: Keys.mcpEnabled)
        if defaults.object(forKey: Keys.allowRuntimeAuto) == nil {
            self.allowRuntimeWithoutConfirmation = true
        } else {
            self.allowRuntimeWithoutConfirmation = defaults.bool(forKey: Keys.allowRuntimeAuto)
        }
        self.strictRedaction = defaults.bool(forKey: Keys.strictRedaction)
        let stored = defaults.stringArray(forKey: Keys.disabledTools) ?? []
        self.disabledTools = Set(stored)
    }

    func isToolEnabled(_ toolName: String) -> Bool {
        !disabledTools.contains(toolName)
    }

    func setTool(_ toolName: String, enabled: Bool) {
        if enabled {
            disabledTools.remove(toolName)
        } else {
            disabledTools.insert(toolName)
        }
    }

    func requiresConfirmation(for riskLevel: AIToolRiskLevel, source: AIControlSource) -> Bool {
        switch riskLevel {
        case .readOnly:
            return false
        case .runtime:
            return source == .mcp && !allowRuntimeWithoutConfirmation
        case .persistent:
            return true
        }
    }
}
