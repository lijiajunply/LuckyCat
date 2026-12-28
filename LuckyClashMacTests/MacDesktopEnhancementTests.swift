import AppKit
import Darwin
import Foundation
import Testing
@testable import LuckyClashMac

// MARK: - 1. MacLoginItemServiceTests

@Suite(.serialized)
struct MacLoginItemServiceTests {
    private final class MockLoginItemDriver: LoginItemDriver, @unchecked Sendable {
        var status: LoginItemStatus = .notRegistered
        var registerError: Error?
        var unregisterError: Error?
        var statusAfterRegister: LoginItemStatus = .enabled
        var statusAfterUnregister: LoginItemStatus = .notRegistered
        var openSettingsCount = 0

        func currentStatus() -> LoginItemStatus { status }

        func register() throws {
            if let registerError {
                throw registerError
            }
            status = statusAfterRegister
        }

        func unregister() throws {
            if let unregisterError {
                throw unregisterError
            }
            status = statusAfterUnregister
        }

        func openSystemSettings() {
            openSettingsCount += 1
        }
    }

    private struct StubError: LocalizedError {
        let errorDescription: String?
    }

    @Test @MainActor func enableDisableAndRequiresApprovalMapping() {
        let driver = MockLoginItemDriver()
        let service = MacLoginItemService(driver: driver)
        #expect(service.status == .notRegistered)
        #expect(!service.isEnabled)

        service.setEnabled(true)
        #expect(service.status == .enabled)
        #expect(service.isEnabled)

        service.setEnabled(false)
        #expect(service.status == .notRegistered)
        #expect(!service.isEnabled)

        driver.statusAfterRegister = .requiresApproval
        service.setEnabled(true)
        #expect(service.status == .requiresApproval)
        #expect(service.status.needsSystemSettingsAction)

        service.openSystemSettings()
        #expect(driver.openSettingsCount == 1)

        driver.status = .notRegistered
        driver.registerError = StubError(errorDescription: "Operation not permitted")
        service.setEnabled(true)
        #expect(service.status == .failed("Operation not permitted"))
        #expect(service.status.needsSystemSettingsAction)
    }
}

// MARK: - 2. MenuBarSpeedFormatterTests

struct MenuBarSpeedFormatterTests {
    @Test func compactRateFormattingBoundaries() {
        #expect(MenuBarSpeedFormatter.compactRate(-100) == "0K")
        #expect(MenuBarSpeedFormatter.compactRate(0) == "0K")
        #expect(MenuBarSpeedFormatter.compactRate(500) == "0K")
        #expect(MenuBarSpeedFormatter.compactRate(1023) == "0K")
        #expect(MenuBarSpeedFormatter.compactRate(1024) == "1K")
        #expect(MenuBarSpeedFormatter.compactRate(12_595) == "12K") // ~12.3 KB/s
        #expect(MenuBarSpeedFormatter.compactRate(512 * 1024) == "512K")
        #expect(MenuBarSpeedFormatter.compactRate(Int64(1.44 * 1024 * 1024)) == "1.4M")
        #expect(MenuBarSpeedFormatter.compactRate(Int64(1.46 * 1024 * 1024)) == "1.5M")
        #expect(MenuBarSpeedFormatter.compactRate(120 * 1024 * 1024) == "120M")
    }

    @Test func stackedAndInlineFormatting() {
        let stacked = MenuBarSpeedFormatter.stackedLines(upload: 128 * 1024, download: Int64(2.4 * 1024 * 1024))
        #expect(stacked.up == "↑128K")
        #expect(stacked.down == "↓2.4M")

        let inline = MenuBarSpeedFormatter.inlineText(upload: 100 * 1024, download: Int64(2.4 * 1024 * 1024))
        #expect(inline == "2.5M/s")
    }

    @Test @MainActor func stackedTemplateImageRendering() {
        let renderer = MenuBarSpeedRenderer.shared
        let first = renderer.stackedImage(upload: 1024, download: 2048)
        #expect(first.isTemplate)
        #expect(first.size == NSSize(width: 48, height: 22))
        let cached = renderer.stackedImage(upload: 1024, download: 2048)
        #expect(first === cached)
    }
}

// MARK: - 3. NetworkStoreConsumerTests

struct NetworkStoreConsumerTests {
    @Test @MainActor func consumerReferenceCountingAndDisconnectStopsStream() {
        let store = NetworkStore(live: ClashLiveClient())
        #expect(!store.isRunning)
        #expect(!store.hasTrafficConsumers)

        // Connection active without consumers stays idle (zero polling).
        store.setConnectionActive(true)
        #expect(!store.isRunning)

        // Main window subscribes -> starts running.
        store.setTrafficMonitorEnabled(owner: "window", enabled: true)
        #expect(store.isRunning)
        #expect(store.activeTrafficConsumers == ["window"])

        // Menu bar subscribes -> still running with 2 consumers.
        store.setTrafficMonitorEnabled(owner: "menubar", enabled: true)
        #expect(store.isRunning)
        #expect(store.activeTrafficConsumers == ["window", "menubar"])

        // Main window closes while menu bar speed is enabled -> keeps running.
        store.setTrafficMonitorEnabled(owner: "window", enabled: false)
        #expect(store.isRunning)
        #expect(store.activeTrafficConsumers == ["menubar"])

        // Menu bar speed disabled -> stops running immediately.
        store.setTrafficMonitorEnabled(owner: "menubar", enabled: false)
        #expect(!store.isRunning)
        #expect(!store.hasTrafficConsumers)

        // Re-enable menu bar speed, then VPN disconnects -> stops running & clears rates.
        store.setTrafficMonitorEnabled(owner: "menubar", enabled: true)
        #expect(store.isRunning)
        store.setConnectionActive(false)
        #expect(!store.isRunning)
        #expect(store.uploadRate == 0)
        #expect(store.downloadRate == 0)
    }
}

// MARK: - 4. ProxyShareShellCommandTests

struct ProxyShareShellCommandTests {
    @Test func unauthenticatedExportCommand() {
        let command = ProxyShareShellCommand.exportCommand(host: "192.168.1.25", port: 7890)
        #expect(
            command == "export https_proxy=http://192.168.1.25:7890 http_proxy=http://192.168.1.25:7890 all_proxy=socks5://192.168.1.25:7890"
        )
    }

    @Test func authenticatedExportCommandPercentEncodesSpecialCharacters() {
        let command = ProxyShareShellCommand.exportCommand(
            host: "192.168.1.25",
            port: 7890,
            username: "lucky@user/1",
            password: "p:a@s/s% 2"
        )
        let expectedAuthority = "lucky%40user%2F1:p%3Aa%40s%2Fs%25%202@192.168.1.25:7890"
        #expect(
            command == "export https_proxy=http://\(expectedAuthority) http_proxy=http://\(expectedAuthority) all_proxy=socks5://\(expectedAuthority)"
        )
    }
}

// MARK: - 5. LANInterfaceEnumeratorTests

struct LANInterfaceEnumeratorTests {
    @Test func filtersVirtualAndLoopbackInterfacesAndSortsEnFirst() {
        let upRunning = UInt32(IFF_UP | IFF_RUNNING)
        let candidates: [LANInterfaceCandidate] = [
            .init(name: "lo0", address: "127.0.0.1", flags: upRunning | UInt32(IFF_LOOPBACK), family: UInt8(AF_INET)),
            .init(name: "utun3", address: "198.18.0.1", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "awdl0", address: "169.254.1.2", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "bridge0", address: "192.168.2.1", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "llw0", address: "192.168.3.1", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "en2", address: "192.168.1.50", flags: UInt32(IFF_UP), family: UInt8(AF_INET)), // not running
            .init(name: "en0", address: "fe80::1", flags: upRunning, family: UInt8(AF_INET6)), // IPv6
            .init(name: "en10", address: "10.0.0.10", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "en5", address: "10.0.0.12", flags: upRunning, family: UInt8(AF_INET)),
            .init(name: "en0", address: "192.168.1.25", flags: upRunning, family: UInt8(AF_INET)),
        ]

        let result = LANInterfaceEnumerator.filterAndSort(candidates)
        #expect(result == [
            LANInterface(name: "en0", address: "192.168.1.25"),
            LANInterface(name: "en5", address: "10.0.0.12"),
            LANInterface(name: "en10", address: "10.0.0.10"),
        ])
    }
}

// MARK: - 6. DiagnosticReportBuilderTests

struct DiagnosticReportBuilderTests {
    @Test func redactsSecretsAndAggregatesEvidence() throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let records = [
            DiagnosticRecord(
                id: UUID(),
                timestamp: now.addingTimeInterval(-30),
                event: "更新订阅失败 https://sub.example.com/api/v1?token=supersecret123&flag=clash"
            ),
            DiagnosticRecord(
                id: UUID(),
                timestamp: now.addingTimeInterval(-20),
                event: "代理共享启动 http://admin:MyP@ssw0rd@192.168.1.25:7890 password=nodeSecret99"
            ),
            DiagnosticRecord(
                id: UUID(),
                timestamp: now.addingTimeInterval(-10),
                event: "PacketTunnel 收到严重内存压力，Wi-Fi 切网后恢复"
            ),
            DiagnosticRecord(
                id: UUID(),
                timestamp: now,
                event: "Go panic crash in trojan://secretPass@example.com:443"
            ),
        ]

        let report = DiagnosticReportBuilder.build(
            records: records,
            memoryFootprintBytes: 24 * 1024 * 1024,
            startupExplanation: "stage=ready token=abc123",
            platform: "macOS",
            osVersion: "Version 15.4",
            appVersion: "1.0 (1)",
            coreVersion: "1.19.0",
            now: now
        )

        #expect(report.oomEventCount == 1)
        #expect(report.crashEventCount == 1)
        #expect(report.pathChangeHistory.count == 1)
        #expect(report.records.count == 4)

        let markdown = DiagnosticReportBuilder.buildMarkdown(from: report)
        let jsonData = try DiagnosticReportBuilder.buildJSON(from: report)
        let jsonText = try #require(String(data: jsonData, encoding: .utf8))

        for output in [markdown, jsonText] {
            #expect(!output.contains("supersecret123"))
            #expect(!output.contains("MyP@ssw0rd"))
            #expect(!output.contains("nodeSecret99"))
            #expect(!output.contains("secretPass"))
            #expect(!output.contains("abc123"))
            #expect(output.contains("[REDACTED]"))
        }
    }
}
