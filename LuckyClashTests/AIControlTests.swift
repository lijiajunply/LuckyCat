import Foundation
import NetworkExtension
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

@MainActor
private final class StubTunnelController: TunnelController {
    func prepare() async throws {}
    func load() async throws -> NETunnelProviderManager? { nil }
    func save(_ manager: NETunnelProviderManager) async throws {}
    func start(_ session: NETunnelProviderSession) throws {}
    func stop(_ connection: NEVPNConnection) {}
}

@Suite(.serialized)
struct AIControlTests {
    @Test func redactorStripsSecretsAndSubscriptionTokens() {
        let subURL = URL(string: "https://sub.example.com/api/v1/client/subscribe?token=secret123&flag=clash")
        #expect(AIRedactor.redactSubscriptionURL(subURL) == "https://sub.example.com/[redacted]")

        let rawLog = "Authorization: Bearer abc.def.ghi password=mysecret /Users/alice/Documents/test 192.168.1.50"
        let normal = AIRedactor.redactLogPayload(rawLog, strict: false)
        #expect(!normal.contains("abc.def.ghi"))
        #expect(!normal.contains("mysecret"))
        #expect(normal.contains("192.168.1.50"))

        let strict = AIRedactor.redactLogPayload(rawLog, strict: true)
        #expect(!strict.contains("192.168.1.50"))
        #expect(!strict.contains("/Users/alice"))
        #expect(strict.contains("[LAN-IP]"))
        #expect(strict.contains("/Users/[redacted]"))
    }

    @Test @MainActor func mcpDisabledBlocksRequestsAndRecordsAudit() async throws {
        let suiteName = "AIControlTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let auditURL = FileManager.default.temporaryDirectory.appending(path: "audit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: auditURL) }

        let vpn = PrototypeVPN(tunnel: StubTunnelController())
        let policy = AIControlPolicy(defaults: defaults)
        policy.isMCPEnabled = false
        let auditLog = AIControlAuditLog(fileURL: auditURL)
        let service = AIControlService(vpn: vpn, policy: policy, auditLog: auditLog)

        let response = await service.execute(AIControlRequest(tool: "get_vpn_status", source: .mcp))
        #expect(!response.ok)
        #expect(response.errorCode == "disabled")
        #expect(auditLog.entries.count == 1)
        #expect(auditLog.entries.first?.succeeded == false)
    }

    @Test @MainActor func l2OverridesRequireConfirmationAndSupportRollback() async throws {
        let suiteName = "AIControlTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let auditURL = FileManager.default.temporaryDirectory.appending(path: "audit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: auditURL) }

        let vpn = PrototypeVPN(tunnel: StubTunnelController())
        await vpn.refresh()
        let originalLibrary = vpn.library
        defer { try? originalLibrary.save() }

        let policy = AIControlPolicy(defaults: defaults)
        policy.isMCPEnabled = true
        let service = AIControlService(vpn: vpn, policy: policy, auditLog: AIControlAuditLog(fileURL: auditURL))

        // Denied by user
        service.confirmationHandler = { _ in false }
        let denied = await service.execute(AIControlRequest(
            tool: "update_overrides",
            arguments: ["addPrependRules": .array([.string("DOMAIN-SUFFIX,example.com,DIRECT")])],
            source: .mcp
        ))
        #expect(!denied.ok)
        #expect(denied.errorCode == "denied")

        // Approved by user
        var capturedRequest: AIControlConfirmationRequest?
        service.confirmationHandler = { req in
            capturedRequest = req
            return true
        }
        let allowed = await service.execute(AIControlRequest(
            tool: "update_overrides",
            arguments: [
                "addPrependRules": .array([.string("DOMAIN-SUFFIX,example.com,DIRECT")]),
                "sniffer": .bool(true)
            ],
            source: .mcp
        ))
        #expect(allowed.ok)
        #expect(allowed.snapshotId != nil)
        #expect(capturedRequest?.riskLevel == .persistent)
        #expect(capturedRequest?.diffLines.contains("+ prependRule: DOMAIN-SUFFIX,example.com,DIRECT") == true)
        #expect(vpn.library.overrides?.prependRules.contains("DOMAIN-SUFFIX,example.com,DIRECT") == true)
        #expect(vpn.library.overrides?.sniffer == true)

        // Rollback restores previous overrides
        let rolled = await service.execute(AIControlRequest(
            tool: "rollback_last_ai_change",
            source: .mcp
        ))
        #expect(rolled.ok)
        #expect(vpn.library.overrides?.prependRules.contains("DOMAIN-SUFFIX,example.com,DIRECT") != true)
    }

    @Test @MainActor func l0StatusAndMockedOutboundIPWork() async throws {
        let suiteName = "AIControlTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let auditURL = FileManager.default.temporaryDirectory.appending(path: "audit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: auditURL) }

        let vpn = PrototypeVPN(tunnel: StubTunnelController())
        let policy = AIControlPolicy(defaults: defaults)
        policy.isMCPEnabled = true
        let service = AIControlService(vpn: vpn, policy: policy, auditLog: AIControlAuditLog(fileURL: auditURL))
        service.outboundIPLookup = {
            OutboundIPReport(
                ip: "203.0.113.10",
                countryCode: "JP",
                country: "Japan",
                kind: .residential,
                organization: "Example ISP",
                asn: 64500,
                source: "test",
                checkedAt: .now
            )
        }

        let ipResponse = await service.execute(AIControlRequest(tool: "check_outbound_ip", source: .mcp))
        #expect(ipResponse.ok)
        #expect(ipResponse.data?.objectValue?["ip"]?.stringValue == "203.0.113.10")
        #expect(ipResponse.data?.objectValue?["countryCode"]?.stringValue == "JP")
    }
}
