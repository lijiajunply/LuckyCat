import SwiftUI

struct SubscriptionManagementView: View {
    let vpn: PrototypeVPN
    let onShowDetail: (UUID) -> Void
    private var subscriptions: [Profile] { vpn.library.profiles.filter { $0.sourceURL != nil } }

    var body: some View {
        PlatformGroupedContent {
            Section {
                if subscriptions.isEmpty {
                    Text("暂无订阅配置").foregroundStyle(.secondary)
                }
                ForEach(subscriptions) { profile in
                    Button { onShowDetail(profile.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name)
                            Text(profile.subscription?.lastUpdated.map { "更新于 \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚无更新时间")
                                .font(.platformFootnote).foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(.primary)
                    .contextMenu {
                        ProfileShareLink(profile: profile) {
                            Label("分享订阅链接", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                Button {
                    Task { await vpn.updateAll() }
                } label: {
                    if vpn.updatingProfileID != nil {
                        ProgressView("正在更新订阅…")
                    } else {
                        Label("更新全部订阅", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(subscriptions.isEmpty || vpn.busy || vpn.switchingProfile)
            } footer: {
                Text("打开 App、回到前台及运行期间每 20 分钟，会检查已到期且开启自动更新的订阅。iOS 仅在前台运行时检查。连接时会尝试热重载，必要时自动重连。引用订阅的自定义配置会联动更新。")
            }
        }
        .navigationTitle("订阅管理")
    }
}
