import SwiftUI

struct MacProfilesView: View {
    let vpn: PrototypeVPN
    @State private var selection: UUID?
    @State private var builder = false
    @State private var deletion: Profile?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(vpn.library.profiles) { profile in
                    VStack(alignment: .leading, spacing: 6) {
                        Label(profile.name, systemImage: vpn.library.selectedProfileID == profile.id ? "checkmark.circle.fill" : "doc.text")
                            .font(.platformBody.weight(.medium))
                        Text("\(profile.nodes.count) 个节点").font(.platformCaption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                    .tag(profile.id)
                    .contextMenu {
                        Button("设为活动配置") { vpn.select(profileID: profile.id) }
                            .disabled(!vpn.canSelectProfile)
                        Button("删除", role: .destructive) { deletion = profile }
                            .disabled(!vpn.canRemoveProfile(profile.id))
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
            if let selection, vpn.library.profiles.contains(where: { $0.id == selection }) {
                ProfileDetailView(vpn: vpn, profileID: selection, embedded: true)
                    .id(selection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("选择配置", systemImage: "folder",
                    description: Text("从列表选择配置以管理节点、订阅与覆写。使用 ⌘O 导入配置。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
