import Foundation
#if !os(macOS)
import WidgetKit
#endif

enum VPNWidgetStatus: String, Codable {
    case disconnected
    case connecting
    case connected
    case disconnecting
    case unknown

    struct Snapshot: Codable {
        let status: VPNWidgetStatus
        let updatedAt: Date

        var expiration: Date? {
            guard status == .connecting || status == .disconnecting else { return nil }
            return updatedAt.addingTimeInterval(10 * 60)
        }

        func status(at date: Date) -> VPNWidgetStatus {
            if let expiration, expiration <= date { return .unknown }
            return status
        }
    }

    static let kind = "LuckyClashVPNStatus"
    static let controlKind = "LuckyClashVPNControl"
    static let connectionURL = URL(string: "luckyclash://connection")!

    private static var snapshotURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.luckyfish.LuckyClash"
        )?.appending(path: "VPNWidgetStatus.json")
    }

    static func snapshot() -> Snapshot? {
        guard let snapshotURL, let data = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    func publish() {
        #if !os(macOS)
        guard let url = Self.snapshotURL else { return }
        let now = Date.now
        guard Self.snapshot()?.status(at: now) != self else { return }
        let snapshot = Snapshot(status: self, updatedAt: now)
        do {
            try JSONEncoder().encode(snapshot).write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            WidgetCenter.shared.reloadTimelines(ofKind: Self.kind)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: Self.controlKind)
            }
        } catch {
            // The shared snapshot is optional and must not interrupt VPN operations.
        }
        #endif
    }
}
