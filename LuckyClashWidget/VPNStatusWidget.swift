import AppIntents
import SwiftUI
import WidgetKit

private struct VPNStatusEntry: TimelineEntry {
    let date: Date
    let status: VPNWidgetStatus
    var expiration: Date? = nil
}

private struct VPNStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> VPNStatusEntry {
        VPNStatusEntry(date: .now, status: .connected)
    }

    func getSnapshot(in context: Context, completion: @escaping (VPNStatusEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VPNStatusEntry>) -> Void) {
        let entry = currentEntry()
        var entries = [entry]
        if let expiration = entry.expiration {
            entries.append(VPNStatusEntry(date: expiration, status: .unknown))
        }
        completion(Timeline(entries: entries, policy: .after(entry.date.addingTimeInterval(30 * 60))))
    }

    private func currentEntry() -> VPNStatusEntry {
        let now = Date.now
        let snapshot = VPNWidgetStatus.snapshot()
        return VPNStatusEntry(
            date: now,
            status: snapshot?.status(at: now) ?? .unknown,
            expiration: snapshot?.expiration.flatMap { $0 > now ? $0 : nil }
        )
    }
}

private struct VPNStatusView: View {
    @Environment(\.widgetFamily) private var family
    let entry: VPNStatusEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Label(title, systemImage: symbol)
            case .accessoryRectangular:
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LuckyClash").font(.caption).foregroundStyle(.secondary)
                        Label(title, systemImage: symbol).font(.headline)
                    }
                    Spacer(minLength: 0)
                    controlButton
                }
            default:
                homeScreenView
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .widgetURL(VPNWidgetStatus.connectionURL)
        .containerBackground(for: .widget) {
            Color(.systemBackground)
            if family == .systemSmall || family == .systemMedium {
                LinearGradient(colors: [tint.opacity(0.13), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }

    private var homeScreenView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 44, height: 44)
                    .background(tint.opacity(0.14), in: Circle())
                    .widgetAccentable()
                    .accessibilityHidden(true)
                Spacer(minLength: 8)
                controlButton
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 3) {
                Text("LuckyClash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title2.bold())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder private var controlButton: some View {
        if #available(iOS 18.0, *), entry.status == .connected || entry.status == .disconnected {
            let label: LocalizedStringKey = entry.status == .connected ? "断开 VPN" : "连接 VPN"
            Button(intent: SetVPNControlIntent(value: entry.status == .disconnected)) {
                Image(systemName: "power")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .background(.primary.opacity(0.08), in: Circle())
            .accessibilityLabel(label)
        }
    }

    private var title: LocalizedStringKey {
        switch entry.status {
        case .connected: "已连接"
        case .connecting: "连接中"
        case .disconnecting: "断开中"
        case .disconnected: "未连接"
        case .unknown: "状态未知"
        }
    }

    private var symbol: String {
        switch entry.status {
        case .connected: "checkmark.shield.fill"
        case .connecting, .disconnecting: "arrow.clockwise"
        case .disconnected: "shield.slash"
        case .unknown: "questionmark.circle"
        }
    }

    private var tint: Color {
        switch entry.status {
        case .connected: .green
        case .connecting, .disconnecting: .orange
        case .disconnected, .unknown: .secondary
        }
    }
}

struct VPNStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: VPNWidgetStatus.kind, provider: VPNStatusProvider()) { entry in
            VPNStatusView(entry: entry)
        }
        .configurationDisplayName("VPN 连接状态")
        .description("查看 LuckyClash 的 VPN 连接状态，轻点即可打开连接页。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct LuckyClashWidgetBundle: WidgetBundle {
    var body: some Widget {
        VPNStatusWidget()
        if #available(iOS 18.0, *) {
            VPNControlWidget()
        }
    }
}
