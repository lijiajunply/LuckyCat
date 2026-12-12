import SwiftUI

struct MacProfilesView: View {
    let vpn: PrototypeVPN
    let onImportFile: () -> Void
    let onPaste: () -> Void
    let onImportURL: () -> Void
    let onShowConnection: () -> Void
    let onShowInfo: () -> Void

    private enum Page: String, CaseIterable {
        case nodes = "节点与策略"
        case library = "配置管理"
    }

    @State private var page = Page.nodes
    @State private var builder = false
    @State private var deletion: Profile?
    @State private var detailProfileID: UUID?
    @State private var query = ""

    private var matchingProfiles: [Profile] {
        vpn.library.profiles.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || ($0.sourceURL?.host()?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if page == .nodes, !vpn.library.profiles.isEmpty {
                ProfilesView(vpn: vpn,
                    onShowDetail: { detailProfileID = $0 },
                    onDelete: { deletion = $0 },
                    onShowConnection: onShowConnection,
                    onShowInfo: onShowInfo)
            } else {
                library
            }
        }
        .sheet(isPresented: $builder) {
            NavigationStack {
                CustomProfileBuilderView(vpn: vpn)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { builder = false }
                        }
                    }
            }.frame(minWidth: 680, minHeight: 560)
        }
        .sheet(isPresented: Binding(
            get: { detailProfileID != nil },
            set: { if !$0 { detailProfileID = nil } }
        )) {
            if let detailProfileID {
                ProfileDetailView(vpn: vpn, profileID: detailProfileID)
                    .frame(minWidth: 600, minHeight: 500)
            }
        }
        .alert("删除配置？", isPresented: Binding(
            get: { deletion != nil },
            set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { profile in
            Button("取消", role: .cancel) { deletion = nil }
            Button("删除", role: .destructive) {
                Task { await vpn.remove(profile) }
                deletion = nil
            }
        } message: { profile in
            Text("将从本机删除「\(profile.name)」及其节点凭据。")
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Picker("配置视图", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .accessibilityIdentifier("mac-profiles-view")

            Spacer(minLength: 0)
            if !vpn.library.profiles.isEmpty {
                Picker("当前配置", selection: Binding(
                    get: { vpn.library.selectedProfileID },
                    set: { if let id = $0 { vpn.select(profileID: id) } }
                )) {
                    Text("选择配置").tag(nil as UUID?)
                    ForEach(vpn.library.profiles) { profile in
                        Text(profile.name).tag(Optional(profile.id))
                    }
                }
                .frame(maxWidth: 260)
                .disabled(!vpn.canSelectProfile)
                .accessibilityIdentifier("mac-active-profile")
            }
            addProfileMenu
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var addProfileMenu: some View {
        Menu {
            Button("从文件导入", systemImage: "document.badge.plus", action: onImportFile)
            Button("粘贴配置", systemImage: "clipboard", action: onPaste)
            Button("从 URL 导入", systemImage: "link", action: onImportURL)
            Divider()
            Button("自定义配置", systemImage: "slider.horizontal.3") { builder = true }
        } label: {
            Label("添加配置", systemImage: "plus")
        }
        .accessibilityIdentifier("add-profile")
        .disabled(vpn.busy || vpn.switchingProfile)
    }

    private var library: some View {
        NavigationStack {
            ScrollView {
                if vpn.library.profiles.isEmpty {
                    ContentUnavailableView {
                        Label("选择配置", systemImage: "folder")
                    } description: {
                        Text("导入订阅、配置文件或创建自定义配置，即可管理节点与策略。")
                    } actions: {
                        Button("从 URL 导入", action: onImportURL)
                            .buttonStyle(.borderedProminent)
                            .disabled(vpn.busy || vpn.switchingProfile)
                        Button("从文件导入（⌘O）", action: onImportFile)
                            .disabled(vpn.busy || vpn.switchingProfile)
                    }
                    .frame(maxWidth: .infinity, minHeight: 320)
                } else if matchingProfiles.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16)], spacing: 16) {
                        ForEach(matchingProfiles) { profile in
                            profileCard(profile)
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle("配置管理")
            .searchable(text: $query, prompt: "搜索配置名称或来源")
            .toolbar {
                Button("全部更新", systemImage: "arrow.clockwise") {
                    Task { await vpn.updateAll() }
                }
                .disabled(vpn.busy || vpn.switchingProfile || !vpn.library.profiles.contains { $0.sourceURL != nil })
            }
        }
    }

    private func profileCard(_ profile: Profile) -> some View {
        let selected = vpn.library.selectedProfileID == profile.id
        return VStack(alignment: .leading, spacing: 14) {
            Button {
                vpn.select(profileID: profile.id)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: profile.sourceURL == nil ? "doc.text" : "cloud")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                        Text("\(sourceTitle(profile)) · \(profile.nodes.count) 个节点")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .accessibilityLabel(selected ? "当前配置" : "设为活动配置")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!vpn.canSelectProfile)
            .accessibilityIdentifier("mac-select-profile-\(profile.name)")

            if let subscription = profile.subscription {
                VStack(alignment: .leading, spacing: 6) {
                    Text(ImportSummary.flow(subscription))
                    Text("到期：\(ImportSummary.expiry(subscription.expire))")
                    if let updated = subscription.lastUpdated {
                        Text("上次更新：\(updated.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if profile.sourceURL != nil {
                Toggle("自动更新", isOn: Binding(
                    get: { vpn.library.profiles.first { $0.id == profile.id }?.autoUpdateEnabled ?? true },
                    set: { vpn.setAutoUpdate($0, for: profile.id) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(vpn.busy || vpn.switchingProfile)
            }
            Divider()
            HStack {
                Button("详情与编辑", systemImage: "square.and.pencil") { detailProfileID = profile.id }
                    .accessibilityIdentifier("mac-edit-profile-\(profile.name)")
                Spacer(minLength: 0)
                if profile.sourceURL != nil {
                    if vpn.updatingProfileID == profile.id {
                        ProgressView().controlSize(.small).accessibilityLabel("正在更新")
                    } else {
                        Button("更新订阅", systemImage: "arrow.clockwise") {
                            Task { await vpn.update(profile) }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(!vpn.canUpdateProfile(profile.id))
                    }
                }
                ProfileShareLink(profile: profile) {
                    Label(ProfileShare.actionTitle(for: profile), systemImage: "square.and.arrow.up")
                }
                .labelStyle(.iconOnly)
                Button("删除配置", systemImage: "trash", role: .destructive) { deletion = profile }
                    .labelStyle(.iconOnly)
                    .disabled(!vpn.canRemoveProfile(profile.id))
            }
            .buttonStyle(.borderless)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: selected ? 2 : 1)
        }
        .contextMenu {
            Button("设为活动配置") { vpn.select(profileID: profile.id) }
                .disabled(!vpn.canSelectProfile || selected)
            Button("查看节点与策略") {
                vpn.select(profileID: profile.id)
                page = .nodes
            }
            .disabled(!vpn.canSelectProfile)
            Button("详情与编辑") { detailProfileID = profile.id }
            Button("删除", role: .destructive) { deletion = profile }
                .disabled(!vpn.canRemoveProfile(profile.id))
        }
    }

    private func sourceTitle(_ profile: Profile) -> String {
        if profile.customRecipe != nil { return "自定义配置" }
        return profile.sourceURL?.host() ?? "本地配置"
    }
}
