import SwiftUI

struct MacProfilesView: View {
    let vpn: PrototypeVPN
    @State private var builder = false
    @State private var deletion: Profile?

    var body: some View {
        NavigationStack {
            PlatformGroupedContent {
                Section {
                    if vpn.library.profiles.isEmpty {
                        ContentUnavailableView("选择配置", systemImage: "folder",
                            description: Text("导入配置后，即可在这里管理节点、订阅与覆写。使用 ⌘O 导入配置。"))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(vpn.library.profiles) { profile in
                            NavigationLink {
                                ProfileDetailView(vpn: vpn, profileID: profile.id, embedded: true)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "doc.text.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(.blue)
                                        .frame(width: 32)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(profile.name).font(.platformBody.weight(.medium))
                                        Text("\(profile.nodes.count) 个节点")
                                            .font(.platformCaption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if vpn.library.selectedProfileID == profile.id {
                                        Text("当前配置").font(.platformCaption).foregroundStyle(.secondary)
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.vertical, 5)
                            }
                            .contextMenu {
                                Button("设为活动配置") { vpn.select(profileID: profile.id) }
                                    .disabled(!vpn.canSelectProfile)
                                Button("删除", role: .destructive) { deletion = profile }
                                    .disabled(!vpn.canRemoveProfile(profile.id))
                            }
                        }
                    }
                } header: {
                    Text("我的配置")
                } footer: {
                    Text("选择配置以管理节点、订阅与覆写。右键点击配置可切换活动配置。")
                }
            }
            .navigationTitle("配置")
            .toolbar {
                Button("自定义配置", systemImage: "slider.horizontal.3") { builder = true }
                Button("全部更新", systemImage: "arrow.clockwise") { Task { await vpn.updateAll() } }
                    .disabled(vpn.busy || vpn.switchingProfile)
            }
            .sheet(isPresented: $builder) {
                NavigationStack {
                    CustomProfileBuilderView(vpn: vpn)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { builder = false } } }
                }.frame(minWidth: 680, minHeight: 560)
            }
            .alert("删除配置？", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } })) {
                Button("取消", role: .cancel) { deletion = nil }
                Button("删除", role: .destructive) {
                    if let deletion { Task { await vpn.remove(deletion) } }
                    deletion = nil
                }
            }
        }
    }
}
