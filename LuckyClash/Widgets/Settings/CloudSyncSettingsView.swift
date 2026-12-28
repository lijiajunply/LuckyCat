import SwiftUI

struct CloudSyncSettingsView: View {
    let vpn: PrototypeVPN

    @State private var showingPassphraseSetup = false
    @State private var showingUnlockSheet = false
    @State private var showingOverwriteConfirm = false
    @State private var showingRedownloadConfirm = false
    @State private var pendingEncryptionMode: SyncEncryptionMode?
    @State private var feedbackMessage: String?

    private var sync: CloudSyncService { vpn.cloudSync }

    var body: some View {
        Form {
            statusSection
            masterToggleSection
            scopeSection
            encryptionSection
            maintenanceSection
            if let feedbackMessage {
                Section {
                    Text(feedbackMessage)
                        .font(.platformFootnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .platformGroupedForm()
        .navigationTitle("iCloud 同步")
        .sheet(isPresented: $showingPassphraseSetup, onDismiss: { pendingEncryptionMode = nil }) {
            CloudSyncPassphraseSetupSheet(
                title: sync.options.encryptionMode == .passphrase ? "更改同步口令" : "设置同步口令"
            ) { passphrase in
                try await sync.switchEncryptionMode(to: .passphrase, passphrase: passphrase)
                feedbackMessage = "已启用自定义口令端到端加密。"
            }
        }
        .sheet(isPresented: $showingUnlockSheet) {
            CloudSyncUnlockSheet(sync: sync) {
                feedbackMessage = "云端数据已解锁并完成合并。"
            }
        }
        .alert("以本机数据覆盖云端？", isPresented: $showingOverwriteConfirm) {
            Button("取消", role: .cancel) {}
            Button("覆盖云端", role: .destructive) {
                Task {
                    await sync.overwriteCloudWithLocal(rotateKeychainKey: false)
                    feedbackMessage = "已触发以本机数据全量覆盖云端。"
                }
            }
        } message: {
            Text("将使用当前设备上的配置、全局覆写与偏好设置重新上传并覆盖 iCloud 中的对应记录。")
        }
        .alert("从云端重新全量拉取？", isPresented: $showingRedownloadConfirm) {
            Button("取消", role: .cancel) {}
            Button("重新拉取") {
                Task {
                    await sync.redownloadFromCloud()
                    feedbackMessage = "已重新从 iCloud 拉取并合并云端数据。"
                }
            }
        } message: {
            Text("将重置本机同步游标并从 iCloud 重新拉取全部记录。本机独有配置不会被删除，同 ID 冲突将自动保留副本。")
        }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                statusIcon
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(statusHeadline)
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.platformFootnote)
                        .foregroundStyle(.secondary)
                    if sync.options.enabled {
                        Text(scopeSummaryText)
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if sync.options.enabled {
                    Button("立即同步") {
                        feedbackMessage = nil
                        Task { await sync.syncNow() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(sync.state == .syncing || sync.state == .checkingAccount)
                }
            }
            .padding(.vertical, 4)

            if sync.state == .needsPassphrase {
                Button {
                    showingUnlockSheet = true
                } label: {
                    Label("输入同步口令以解锁云端数据", systemImage: "key.fill")
                }
                .tint(.orange)
            }
        } header: {
            Text("同步状态")
        }
    }

    private var masterToggleSection: some View {
        Section {
            Toggle("启用 iCloud 自动同步", isOn: Binding(
                get: { sync.options.enabled },
                set: { enabled in
                    feedbackMessage = nil
                    Task { await sync.setEnabled(enabled) }
                }
            ))
            .accessibilityIdentifier("icloud-sync-enabled-toggle")
        } footer: {
            Text("基于 Apple 原生 CloudKit 私有数据库增量同步。首次开启采用合并策略，不会清空已有配置。")
        }
    }

    private var scopeSection: some View {
        Section {
            Toggle("配置与订阅（含自定义聚合）", isOn: optionBinding(\.syncProfiles))
            Toggle("全局覆写与附加规则", isOn: optionBinding(\.syncOverrides))
            Toggle("策略组选中节点", isOn: optionBinding(\.syncGroupSelections))
            Toggle("外观与通用偏好", isOn: optionBinding(\.syncPreferences))
            Toggle("同步后自动热重载活动配置", isOn: optionBinding(\.autoReloadOnRemoteChange))
        } header: {
            Text("同步范围")
        } footer: {
            Text("关闭「策略组选中节点」可让手机与电脑各自独立选择节点，互不干扰。关闭自动热重载时，收到活动配置变更会在配置页顶部提示手动应用。")
        }
        .disabled(!sync.options.enabled)
    }

    private var encryptionSection: some View {
        Section {
            Picker("加密模式", selection: Binding(
                get: { sync.options.encryptionMode },
                set: { newMode in
                    guard newMode != sync.options.encryptionMode else { return }
                    if newMode == .passphrase {
                        pendingEncryptionMode = .passphrase
                        showingPassphraseSetup = true
                    } else {
                        Task {
                            do {
                                try await sync.switchEncryptionMode(to: newMode)
                                feedbackMessage = "已切换为「\(newMode.title)」。"
                            } catch {
                                feedbackMessage = error.localizedDescription
                            }
                        }
                    }
                }
            )) {
                ForEach(SyncEncryptionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if sync.options.encryptionMode == .passphrase {
                Button("更改同步口令…") {
                    showingPassphraseSetup = true
                }
            }
        } header: {
            Text("端到端加密（推荐）")
        } footer: {
            #if os(macOS)
            Text("\(sync.options.encryptionMode.description) 节点凭据与订阅链接在离开设备前经 AES-256-GCM 加密。VPN 授权、本地代理端口、局域网共享凭据与 AI 调控密钥绝不会同步。")
            #else
            Text("\(sync.options.encryptionMode.description) 节点凭据与订阅链接在离开设备前经 AES-256-GCM 加密。VPN 授权、本地代理端口与局域网共享凭据绝不会同步。")
            #endif
        }
    }

    private var maintenanceSection: some View {
        Section("冲突与维护") {
            NavigationLink {
                CloudSyncHistoryAndConflictsView(vpn: vpn)
            } label: {
                HStack {
                    Label("同步历史与冲突记录", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    Spacer()
                    let count = sync.unresolvedConflicts.count
                    if count > 0 {
                        Text("\(count) 个待处理")
                            .font(.platformCaption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("0 个待处理")
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button("以本机数据覆盖云端…", role: .destructive) {
                showingOverwriteConfirm = true
            }
            .disabled(!sync.options.enabled || sync.state == .syncing)

            Button("从云端重新全量拉取…") {
                showingRedownloadConfirm = true
            }
            .disabled(!sync.options.enabled || sync.state == .syncing)
        }
    }

    // MARK: - Helpers

    @ViewBuilder private var statusIcon: some View {
        switch sync.state {
        case .disabled:
            Image(systemName: "icloud.slash")
                .font(.title2)
                .foregroundStyle(.secondary)
        case .checkingAccount, .syncing:
            ProgressView()
        case .unavailable:
            Image(systemName: "exclamationmark.icloud")
                .font(.title2)
                .foregroundStyle(.orange)
        case .needsPassphrase:
            Image(systemName: "lock.icloud")
                .font(.title2)
                .foregroundStyle(.orange)
        case .idle:
            Image(systemName: "checkmark.icloud.fill")
                .font(.title2)
                .foregroundStyle(.green)
        case .error:
            Image(systemName: "xmark.icloud")
                .font(.title2)
                .foregroundStyle(.red)
        }
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh-Hans")
        formatter.unitsStyle = .short
        return formatter
    }()

    private var statusHeadline: String {
        switch sync.state {
        case .disabled:
            return "iCloud 自动同步未启用"
        case .checkingAccount:
            return "正在检查 iCloud 账号…"
        case .unavailable:
            return "iCloud 暂不可用"
        case .needsPassphrase:
            return "等待输入同步口令"
        case .syncing:
            return "正在与 iCloud 同步…"
        case .idle(let lastSyncedAt, let lastDevice):
            let timeText: String
            if let lastSyncedAt {
                timeText = Self.relativeDateFormatter.localizedString(for: lastSyncedAt, relativeTo: Date())
            } else {
                timeText = "尚未同步"
            }
            if let lastDevice, !lastDevice.isEmpty {
                return "已同步 · \(timeText)（来自 \(lastDevice)）"
            }
            return "已同步 · \(timeText)"
        case .error:
            return "同步出现异常"
        }
    }

    private var statusSubtitle: String {
        switch sync.state {
        case .disabled:
            return "开启后可在您的 iPhone、iPad 与 Mac 间自动同步配置与覆写规则。"
        case .checkingAccount:
            return "正在验证当前 Apple ID 的 CloudKit 容器权限。"
        case .unavailable(let reason):
            return reason
        case .needsPassphrase:
            return "云端记录使用自定义口令加密，输入口令后立即解密合并。"
        case .syncing:
            return "正在执行增量拉取与加密上传。"
        case .idle:
            return "配置变更将自动防抖去重并在多端同步。"
        case .error(let detail):
            return detail
        }
    }

    private var scopeSummaryText: String {
        var parts: [String] = []
        if sync.options.syncProfiles {
            parts.append("\(vpn.library.profiles.count) 个配置")
        }
        if sync.options.syncOverrides {
            parts.append("全局覆写")
        }
        if sync.options.syncGroupSelections {
            parts.append("策略组节点")
        }
        if sync.options.syncPreferences {
            parts.append("偏好设置")
        }
        return parts.isEmpty ? "尚未勾选同步项" : "已同步范围：" + parts.joined(separator: " · ")
    }

    private func optionBinding(_ keyPath: WritableKeyPath<CloudSyncOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { sync.options[keyPath: keyPath] },
            set: { value in
                Task {
                    await sync.updateOptions { options in
                        options[keyPath: keyPath] = value
                    }
                }
            }
        )
    }
}

// MARK: - History & Conflicts View

struct CloudSyncHistoryAndConflictsView: View {
    let vpn: PrototypeVPN
    var onShowProfile: ((UUID) -> Void)? = nil

    private var sync: CloudSyncService { vpn.cloudSync }

    var body: some View {
        Form {
            Section {
                if sync.conflicts.isEmpty {
                    Text("当前没有同步冲突记录。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(sync.conflicts) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(item.title, systemImage: item.resolved ? "checkmark.circle" : "exclamationmark.triangle.fill")
                                    .font(.headline)
                                    .foregroundStyle(item.resolved ? Color.secondary : Color.orange)
                                Spacer()
                                Text(item.occurredAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.platformCaption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.summary)
                                .font(.platformFootnote)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                if let copyID = item.conflictCopyProfileID,
                                   let onShowProfile,
                                   vpn.library.profiles.contains(where: { $0.id == copyID }) {
                                    Button("查看冲突副本") {
                                        onShowProfile(copyID)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                if !item.resolved {
                                    Button("标记已处理") {
                                        sync.resolveConflict(id: item.id)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                HStack {
                    Text("冲突记录")
                    Spacer()
                    if sync.conflicts.contains(where: \.resolved) {
                        Button("清除已处理") {
                            sync.clearResolvedConflicts()
                        }
                        .font(.platformCaption)
                    }
                }
            }

            Section("同步历史") {
                if sync.history.isEmpty {
                    Text("暂无同步记录。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(sync.history) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: iconName(for: entry.direction))
                                .foregroundStyle(iconColor(for: entry.direction))
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.summary)
                                    .font(.platformCallout)
                                HStack(spacing: 6) {
                                    Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    if let device = entry.deviceName, !device.isEmpty {
                                        Text("· \(device)")
                                    }
                                }
                                .font(.platformCaption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .platformGroupedForm()
        .navigationTitle("同步历史与冲突")
    }

    private func iconName(for direction: SyncHistoryEntry.Direction) -> String {
        switch direction {
        case .upload: "icloud.and.arrow.up"
        case .download: "icloud.and.arrow.down"
        case .conflict: "exclamationmark.triangle"
        case .system: "info.circle"
        }
    }

    private func iconColor(for direction: SyncHistoryEntry.Direction) -> Color {
        switch direction {
        case .upload: .blue
        case .download: .green
        case .conflict: .orange
        case .system: .secondary
        }
    }
}

// MARK: - Profiles Conflict & Remote Update Banner

struct CloudSyncProfilesBannerView: View {
    let vpn: PrototypeVPN
    var onShowDetail: ((UUID) -> Void)? = nil

    @State private var showingConflictsSheet = false
    @State private var showingUnlockSheet = false

    private var sync: CloudSyncService { vpn.cloudSync }

    var hasVisibleBanner: Bool {
        (!sync.unresolvedConflicts.isEmpty && !sync.bannerDismissedForSession)
            || sync.pendingRemoteUpdate != nil
            || sync.state == .needsPassphrase
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !sync.unresolvedConflicts.isEmpty && !sync.bannerDismissedForSession,
               let latest = sync.unresolvedConflicts.first {
                bannerCard(tint: .orange) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            "检测到 \(sync.unresolvedConflicts.count) 个配置同步冲突",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        Text(latest.summary)
                            .font(.platformFootnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("查看处理") {
                                showingConflictsSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            Button("稍后处理") {
                                sync.dismissConflictBannerForSession()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }

            if let update = sync.pendingRemoteUpdate {
                bannerCard(tint: .accentColor) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("配置已从 iCloud 更新", systemImage: "icloud.and.arrow.down.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(update.message)
                            .font(.platformFootnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("立即应用") {
                                Task { await sync.applyPendingRemoteUpdate() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            Button("忽略") {
                                sync.dismissPendingRemoteUpdate()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }

            if sync.state == .needsPassphrase {
                bannerCard(tint: .orange) {
                    HStack(spacing: 10) {
                        Label("iCloud 同步需要输入同步口令以解密数据", systemImage: "lock.icloud.fill")
                            .font(.platformFootnote)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("输入口令") {
                            showingUnlockSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        }
        .sheet(isPresented: $showingConflictsSheet) {
            NavigationStack {
                CloudSyncHistoryAndConflictsView(vpn: vpn) { profileID in
                    showingConflictsSheet = false
                    onShowDetail?(profileID)
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingConflictsSheet = false }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 420)
            #endif
        }
        .sheet(isPresented: $showingUnlockSheet) {
            CloudSyncUnlockSheet(sync: sync, onUnlocked: {})
        }
    }

    private func bannerCard<Content: View>(tint: Color, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.28), lineWidth: 1)
            }
    }
}

// MARK: - Passphrase Sheets

private struct CloudSyncPassphraseSetupSheet: View {
    let title: String
    let onSave: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("输入同步口令（至少 8 位）", text: $passphrase)
                    SecureField("再次确认同步口令", text: $confirmPassphrase)
                } footer: {
                    Text("口令仅保存在本机钥匙串中，不会上传至 iCloud。其他设备开启同步时需输入相同口令。")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .platformSheetForm()
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        save()
                    }
                    .disabled(saving || passphrase.count < 8 || passphrase != confirmPassphrase)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 240)
        #endif
    }

    private func save() {
        guard passphrase.count >= 8 else {
            errorMessage = "同步口令长度至少为 8 位。"
            return
        }
        guard passphrase == confirmPassphrase else {
            errorMessage = "两次输入的口令不一致。"
            return
        }
        saving = true
        errorMessage = nil
        Task {
            defer { saving = false }
            do {
                try await onSave(passphrase)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct CloudSyncUnlockSheet: View {
    let sync: CloudSyncService
    let onUnlocked: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var unlocking = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("输入同步口令", text: $passphrase)
                } footer: {
                    Text("请输入您在其他设备上设置的 iCloud 同步口令。如果忘记口令，可在 iCloud 同步设置中选择「以本机数据覆盖云端」重置。")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .platformSheetForm()
            .navigationTitle("解锁 iCloud 同步")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(unlocking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(unlocking ? "验证中…" : "解锁") {
                        unlock()
                    }
                    .disabled(unlocking || passphrase.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 220)
        #endif
    }

    private func unlock() {
        unlocking = true
        errorMessage = nil
        Task {
            defer { unlocking = false }
            do {
                try await sync.unlock(passphrase: passphrase)
                onUnlocked()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
