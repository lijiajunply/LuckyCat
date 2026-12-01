import Foundation
import NetworkExtension
#if os(macOS)
import Darwin
#endif

/// Narrow system boundary. Configuration/import/selection remain in PrototypeVPN.
@MainActor
protocol TunnelController {
    func prepare() async throws
    func load() async throws -> NETunnelProviderManager?
    func save(_ manager: NETunnelProviderManager) async throws
    func start(_ session: NETunnelProviderSession) throws
    func stop(_ connection: NEVPNConnection)
    func send(_ data: Data, through session: NETunnelProviderSession, responseHandler: @escaping (Data?) -> Void) throws
}

extension TunnelController {
    func send(_ data: Data, through session: NETunnelProviderSession, responseHandler: @escaping (Data?) -> Void) throws {
        try session.sendProviderMessage(data, responseHandler: responseHandler)
    }
}

@MainActor
final class SystemTunnelController: TunnelController {
    private let preparation: () async throws -> Void

    init(preparation: @escaping () async throws -> Void = {}) {
        self.preparation = preparation
    }

    func prepare() async throws { try await preparation() }

    func load() async throws -> NETunnelProviderManager? {
        let matches = try await NETunnelProviderManager.loadAllFromPreferences().filter {
            guard let provider = $0.protocolConfiguration as? NETunnelProviderProtocol else { return false }
            let matches = provider.providerBundleIdentifier == PlatformEnvironment.providerIdentifier
                && provider.providerConfiguration?[PrototypeStore.configurationIdentifierKey] as? String
                    == PrototypeStore.configurationIdentifier
            #if os(macOS)
            if matches, (provider.providerConfiguration?["macOwnerUID"] as? NSNumber)?.uint32Value != getuid() {
                throw ClashLiveFailure.rejected("系统 VPN 属于其他用户会话，无法从当前用户控制。")
            }
            #endif
            return matches
        }
        guard matches.count <= 1 else { throw PrototypeError.duplicateConfiguration }
        return matches.first
    }

    func save(_ manager: NETunnelProviderManager) async throws {
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
    }
    func start(_ session: NETunnelProviderSession) throws { try session.startTunnel(options: nil) }
    func stop(_ connection: NEVPNConnection) { connection.stopVPNTunnel() }
}
