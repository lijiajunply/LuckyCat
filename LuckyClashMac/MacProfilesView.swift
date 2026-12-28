import NetworkExtension
import SwiftUI

struct MacProfilesView: View {
    let vpn: PrototypeVPN
    let onImportFile: () -> Void
    let onPaste: () -> Void
    let onImportURL: () -> Void
    let onShowConnection: () -> Void
    let onShowInfo: () -> Void

    private enum ViewMode: String, CaseIterable {
        case nodes = "节点与策略"
        case library = "配置管理"
    }

    private enum SortOrder: String, CaseIterable {
        case configuration = "配置顺序"
        case latency = "延迟升序"
        case name = "名称"
    }

    @State private var mode = ViewMode.nodes
    @State private var builder = false
    @State private var deletion: Profile?
    @State private var detailProfileID: UUID?
    @State private var query = ""

    @AppStorage("strategyGroupTabs") private var usesTabs = false
    @AppStorage("nodeGridLayout") private var usesGrid = false
    @AppStorage("hideTimedOutNodes") private var hidesTimedOut = false
    @AppStorage("nodeSortOrder") private var sortOrder = SortOrder.configuration
    @State private var expandedGroups: Set<String> = []
    @State private var selectedGroup: String?
    @State private var testingGroup: String?

    private var activeProfile: Profile? { vpn.library.selectedProfile }

    private var matchingProfiles: [Profile] {
        vpn.library.profiles.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || ($0.sourceURL?.host()?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                Group {
                    if mode == .nodes, let profile = activeProfile {
                        nodesContent(profile)
                    } else {
                        libraryContent
                    }
                }
                .background(MacSurface.canvas)
                .navigationTitle(mode == .nodes ? "配置" : "配置管理")
                .searchable(
                    text: $query,
                    prompt: mode == .nodes ? "搜索节点或策略组" : "搜索配置名称或来源"
                )
                .task(id: "\(vpn.status.rawValue)-\(activeProfile?.id.uuidString ?? "")") {
                    await vpn.refreshLiveGroups()
                }
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker("配置视图", selection: $mode) {
                            ForEach(ViewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                        .accessibilityIdentifier("mac-profiles-view")
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        if mode == .nodes, let profile = activeProfile {
                            if vpn.library.profiles.count > 1 {
                                activeProfilePicker
                            }
                            latencyToolbarItem(profile)
                            displayOptionsMenu(profile, scroll: scroll)
                            Button {
                                onShowInfo()
                            } label: {
                                Label("连接信息", systemImage: "info.circle")
                            }
                            .help("查看连接信息")
                            .accessibilityIdentifier("connection-info")
                        } else if !vpn.library.profiles.isEmpty {
                            Button {
                                Task { await vpn.updateAll() }
                            } label: {
                                Label("全部更新", systemImage: "arrow.clockwise")
                            }
                            .help("更新全部订阅")
                            .disabled(
                                vpn.busy || vpn.switchingProfile
                                    || !vpn.library.profiles.contains { $0.sourceURL != nil }
                            )
                        }

                        addProfileMenu
                    }
                }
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
            }
            .frame(minWidth: 680, minHeight: 560)
        }
        .sheet(isPresented: Binding(
            get: { detailProfileID != nil },
            set: { if !$0 { detailProfileID = nil } }
        )) {
            if let detailProfileID {
                ProfileDetailView(vpn: vpn, profileID: detailProfileID)
                    .frame(minWidth: 620, minHeight: 520)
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
        .onChange(of: mode) { _, _ in query = "" }
    }

    // MARK: - Toolbar Controls

    private var activeProfilePicker: some View {
        Picker("当前配置", selection: Binding(
            get: { vpn.library.selectedProfileID },
            set: { if let id = $0 { vpn.select(profileID: id) } }
        )) {
            ForEach(vpn.library.profiles) { profile in
                Text(profile.name).tag(Optional(profile.id))
            }
        }
        .labelsHidden()
        .frame(maxWidth: 180)
        .disabled(!vpn.canSelectProfile)
        .accessibilityIdentifier("mac-active-profile")
    }

    @ViewBuilder private func latencyToolbarItem(_ profile: Profile) -> some View {
        if vpn.latencyTesting, vpn.latencyProfileID == profile.id {
            Button("取消测速") { vpn.cancelLatencyTest() }
        } else {
            Button {
                Task { await vpn.testLatency() }
            } label: {
                Label("延迟测试", systemImage: "speedometer")
            }
            .help("测试全部节点延迟")
            .disabled(vpn.busy)
            .accessibilityIdentifier("latency-test-toolbar")
        }
    }

    private func displayOptionsMenu(_ profile: Profile, scroll: ScrollViewProxy) -> some View {
        Menu {
            Picker("排序", selection: $sortOrder) {
                ForEach(SortOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Toggle("隐藏超时节点", isOn: $hidesTimedOut)
            Toggle("策略组标签页", isOn: $usesTabs)
            Toggle("网格布局", isOn: $usesGrid)
            Divider()
            Button("定位当前节点", systemImage: "scope") {
                query = ""
                hidesTimedOut = false
                let group = profile.clashGroup ?? profile.clashGroups?.first?.name
                let member = group.flatMap { vpn.selectedMember(in: $0, profile: profile) }
                let target: [String]
                if let group, let member {
                    selectedGroup = group
                    expandedGroups.insert(group)
                    target = rowID(member, group: group)
                } else if let name = profile.selectedNode?.name {
                    target = rowID(name, group: nil)
                } else { return }
                Task { @MainActor in
                    await Task.yield()
                    withAnimation { scroll.scrollTo(target, anchor: .center) }
                }
            }
        } label: {
            Label("显示选项", systemImage: "line.3.horizontal.decrease.circle")
        }
        .help("排序、筛选与布局")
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
        .help("导入或新建配置")
        .accessibilityIdentifier("add-profile")
        .disabled(vpn.busy || vpn.switchingProfile)
    }

    // MARK: - Nodes & Strategy Groups View

    private func nodesContent(_ profile: Profile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let banner = CloudSyncProfilesBannerView(vpn: vpn) { detailProfileID = $0 }
                if banner.hasVisibleBanner {
                    banner
                }
                activeProfileSummaryCard(profile)

                if let groups = profile.clashGroups, !groups.isEmpty {
                    strategyGroupsContent(profile: profile, groups: groups)
                } else {
                    flatNodesCard(profile)
                }
            }
            .padding(20)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func activeProfileSummaryCard(_ profile: Profile) -> some View {
        MacCard(padding: 14) {
            HStack(spacing: 12) {
                Image(systemName: profile.sourceURL == nil ? "doc.text.fill" : "cloud.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(profile.name)
                            .font(.headline)
                            .lineLimit(1)
                        MacPillBadge(text: "\(profile.nodes.count) 节点", color: .secondary)
                        if let groups = profile.clashGroups, !groups.isEmpty {
                            MacPillBadge(text: "\(groups.count) 策略组", color: .secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(sourceTitle(profile))
                        if let subscription = profile.subscription {
                            Text("·")
                            Text(ImportSummary.flow(subscription))
                            Text("·")
                            Text("到期 \(ImportSummary.expiry(subscription.expire))")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if profile.sourceURL != nil {
                        if vpn.updatingProfileID == profile.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("更新", systemImage: "arrow.clockwise") {
                                Task { await vpn.update(profile) }
                            }
                            .controlSize(.small)
                            .disabled(!vpn.canUpdateProfile(profile.id))
                            .accessibilityIdentifier("update-profile-\(profile.name)")
                        }
                    }

                    Button("编辑", systemImage: "square.and.pencil") {
                        detailProfileID = profile.id
                    }
                    .controlSize(.small)
                    .disabled(vpn.busy || vpn.switchingProfile)

                    ProfileShareLink(profile: profile) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                    .help(ProfileShare.actionTitle(for: profile))
                    .accessibilityIdentifier("share-profile-\(profile.name)")

                    Button(role: .destructive) {
                        deletion = profile
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("删除配置")
                    .accessibilityIdentifier("delete-profile-\(profile.name)")
                    .disabled(!vpn.canRemoveProfile(profile.id))
                }
            }
        }
    }

    @ViewBuilder private func strategyGroupsContent(profile: Profile, groups: [ClashImportGroup]) -> some View {
        let matching = groups.filter {
            matches($0.name) || vpn.members(for: $0, profileID: profile.id).contains(where: matches)
        }
        let shown = matching.first { $0.name == selectedGroup } ?? matching.first

        if matching.isEmpty {
            ContentUnavailableView.search(text: query)
                .frame(maxWidth: .infinity, minHeight: 260)
        } else if usesTabs, let shown {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(matching, id: \.name) { group in
                            let isSelected = group.name == shown.name
                            Button {
                                selectedGroup = group.name
                            } label: {
                                Text(group.name)
                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? Color.accentColor.opacity(0.16) : MacSurface.cardFill,
                                        in: Capsule()
                                    )
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(
                                                isSelected ? Color.accentColor.opacity(0.4) : MacSurface.border,
                                                lineWidth: 1
                                            )
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2)
                }

                MacCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        groupHeader(shown, profile: profile, expanded: nil)
                        Divider()
                        groupBody(shown, profile: profile)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(matching, id: \.name) { group in
                    let expanded = expandedGroups.contains(group.name) || !query.isEmpty
                    MacCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 0) {
                            groupHeader(group, profile: profile, expanded: expanded)
                            if expanded {
                                Divider()
                                    .padding(.vertical, 10)
                                groupBody(group, profile: profile)
                            }
                        }
                    }
                }
            }
        }
    }

    private func groupHeader(_ group: ClashImportGroup, profile: Profile, expanded: Bool?) -> some View {
        HStack(spacing: 10) {
            if let expanded {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if expandedGroups.contains(group.name) { expandedGroups.remove(group.name) }
                        else { expandedGroups.insert(group.name) }
                    }
                } label: {
                    groupTitle(group, profile: profile, chevron: expanded ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("strategy-group-\(group.name)")
            } else {
                groupTitle(group, profile: profile, chevron: nil)
            }

            if testingGroup == group.name {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在测试组内延迟")
            } else {
                Button {
                    testingGroup = group.name
                    Task {
                        defer { testingGroup = nil }
                        await vpn.testLatency(
                            nodeNames: vpn.members(for: group, profileID: profile.id),
                            testURL: PrototypeVPN.normalizedTestURL(group.testURL)
                        )
                    }
                } label: {
                    Image(systemName: "speedometer")
                }
                .buttonStyle(.borderless)
                .help("测试「\(group.name)」组内延迟")
                .accessibilityLabel("测试组内延迟")
                .disabled(vpn.busy || vpn.latencyTesting || vpn.switchingProfile)
            }
        }
    }

    private func groupTitle(_ group: ClashImportGroup, profile: Profile, chevron: String?) -> some View {
        HStack(spacing: 8) {
            if let chevron {
                Image(systemName: chevron)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(group.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    MacPillBadge(text: group.type, color: .secondary)
                }
                let chain = vpn.strategyChain(from: group.name, profile: profile)
                let detail = chain.count > 1
                    ? chain.dropFirst().joined(separator: " → ")
                    : (group.type == "load-balance" ? "按连接分配" : group.type)
                Text("\(detail) · \(vpn.members(for: group, profileID: profile.id).count) 个成员")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private func groupBody(_ group: ClashImportGroup, profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if group.canPin, let fixed = vpn.fixedMember(in: group.name, profile: profile) {
                HStack {
                    Label("已固定节点「\(fixed)」", systemImage: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                    Button("恢复自动选择", systemImage: "pin.slash") {
                        vpn.unfixGroup(profileID: profile.id, group: group)
                    }
                    .controlSize(.small)
                    .disabled(!vpn.canSwitchNodes(for: profile.id))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            let names = visibleNames(
                vpn.members(for: group, profileID: profile.id),
                profile: profile,
                group: group,
                includeAll: !query.isEmpty && matches(group.name)
            )
            memberCollection(names, profile: profile, group: group)
        }
    }

    private func flatNodesCard(_ profile: Profile) -> some View {
        MacCard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                MacSectionHeader("节点", subtitle: "共 \(profile.nodes.count) 个节点")
                memberCollection(visibleNames(profile.nodes.map(\.name), profile: profile), profile: profile, group: nil)
            }
        }
    }

    @ViewBuilder private func memberCollection(_ names: [String], profile: Profile, group: ClashImportGroup?) -> some View {
        let nodes = Dictionary(profile.nodes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        if names.isEmpty {
            Text("没有符合条件的节点。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        } else if usesGrid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 10)], spacing: 10) {
                ForEach(names, id: \.self) { member in
                    memberCell(member, node: nodes[member], profile: profile, group: group, compactCard: true)
                }
            }
        } else {
            VStack(spacing: 4) {
                ForEach(names, id: \.self) { member in
                    memberCell(member, node: nodes[member], profile: profile, group: group, compactCard: false)
                }
            }
        }
    }

    @ViewBuilder private func memberCell(
        _ member: String,
        node: Profile.Node?,
        profile: Profile,
        group: ClashImportGroup?,
        compactCard: Bool
    ) -> some View {
        let isSelected = group.map { vpn.selectedMember(in: $0.name, profile: profile) == member }
            ?? (profile.selectedOutboundName == member)
        Group {
            if let node {
                ProfileNodeRow(vpn: vpn, profile: profile, node: node, group: group)
                    .id(rowID(member, group: group?.name))
            } else if let group {
                StrategyMemberRow(vpn: vpn, profile: profile, group: group, name: member)
                    .id(rowID(member, group: group.name))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compactCard ? 9 : 7)
        .background {
            if compactCard && !isSelected {
                RoundedRectangle(cornerRadius: MacSurface.itemRadius, style: .continuous)
                    .fill(MacSurface.subtleFill)
            }
        }
        .macHoverRow(selected: isSelected)
    }

    // MARK: - Profile Library View

    private var libraryContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let banner = CloudSyncProfilesBannerView(vpn: vpn) { detailProfileID = $0 }
                if banner.hasVisibleBanner {
                    banner
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                        .frame(maxWidth: 1120)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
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
                .frame(maxWidth: .infinity, minHeight: 360)
            } else if matchingProfiles.isEmpty {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 16)], spacing: 16) {
                    ForEach(matchingProfiles) { profile in
                        profileCard(profile)
                    }
                }
                .padding(20)
                .frame(maxWidth: 1120)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            }
        }
    }

    private func profileCard(_ profile: Profile) -> some View {
        let selected = vpn.library.selectedProfileID == profile.id
        return MacCard(padding: 16, highlighted: selected) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    vpn.select(profileID: profile.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: profile.sourceURL == nil ? "doc.text.fill" : "cloud.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 34, height: 34)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(sourceTitle(profile)) · \(profile.nodes.count) 个节点")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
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
                    VStack(alignment: .leading, spacing: 4) {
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

                Spacer(minLength: 0)
                Divider()

                HStack(spacing: 10) {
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
                            .help("更新订阅")
                            .disabled(!vpn.canUpdateProfile(profile.id))
                        }
                    }
                    ProfileShareLink(profile: profile) {
                        Label(ProfileShare.actionTitle(for: profile), systemImage: "square.and.arrow.up")
                    }
                    .labelStyle(.iconOnly)
                    .help(ProfileShare.actionTitle(for: profile))
                    Button("删除配置", systemImage: "trash", role: .destructive) { deletion = profile }
                        .labelStyle(.iconOnly)
                        .help("删除配置")
                        .disabled(!vpn.canRemoveProfile(profile.id))
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .contextMenu {
            Button("设为活动配置") { vpn.select(profileID: profile.id) }
                .disabled(!vpn.canSelectProfile || selected)
            Button("查看节点与策略") {
                vpn.select(profileID: profile.id)
                mode = .nodes
            }
            .disabled(!vpn.canSelectProfile)
            Button("详情与编辑") { detailProfileID = profile.id }
            Divider()
            Button("删除", role: .destructive) { deletion = profile }
                .disabled(!vpn.canRemoveProfile(profile.id))
        }
    }

    // MARK: - Helpers

    private func visibleNames(
        _ names: [String], profile: Profile, group: ClashImportGroup? = nil, includeAll: Bool = false
    ) -> [String] {
        let testURL = group.map { PrototypeVPN.normalizedTestURL($0.testURL) }
        let delays = hidesTimedOut || sortOrder == .latency
            ? vpn.latencyDelays(profileID: profile.id, testURL: testURL) : [:]
        var seen: Set<String> = []
        let filtered = names.filter { name in
            seen.insert(name).inserted && (includeAll || matches(name))
                && (!hidesTimedOut || (delays[name] ?? 0) >= 0
                    || vpn.latencyState(for: name, profileID: profile.id, testURL: testURL) == .testing)
        }
        switch sortOrder {
        case .configuration: return filtered
        case .name: return filtered.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        case .latency:
            func delay(_ name: String) -> Int { delays[name].flatMap { $0 >= 0 ? $0 : nil } ?? .max }
            return filtered.sorted { first, second in
                let lhs = delay(first), rhs = delay(second)
                return lhs == rhs ? first.localizedStandardCompare(second) == .orderedAscending : lhs < rhs
            }
        }
    }

    private func matches(_ name: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query)
    }

    private func rowID(_ member: String, group: String?) -> [String] {
        group.map { [$0, member] } ?? [member]
    }

    private func sourceTitle(_ profile: Profile) -> String {
        if profile.customRecipe != nil { return "自定义配置" }
        return profile.sourceURL?.host() ?? "本地配置"
    }
}
