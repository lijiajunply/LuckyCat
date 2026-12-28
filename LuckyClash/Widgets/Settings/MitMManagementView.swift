import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Main MitM, Rewrite, and Script Module management screen available from Settings
/// on both iOS and macOS.
struct MitMManagementView: View {
    let vpn: PrototypeVPN

    @State private var showingImportSheet = false
    @State private var showingURLAlert = false
    @State private var importURLText = ""
    @State private var importingRemote = false
    @State private var pendingImportReview: PendingModuleReview?
    @State private var editingArgumentsModule: RewriteModule?
    @State private var refreshingModuleID: UUID?
    @State private var alertMessage: String?

    private var mitm: MitMService { vpn.mitm }

    struct PendingModuleReview: Identifiable {
        let id = UUID()
        let rawContent: String
        let sourceURL: URL?
        let parsed: ParsedModuleDocument
    }

    var body: some View {
        PlatformGroupedContent {
            statusAndTogglesSection
            certificateAndHostnamesSection
            modulesSection
            customRulesAndScriptsSection
            #if os(macOS)
            Section("场景向导") {
                NavigationLink {
                    AppleIntelligenceSetupView(vpn: vpn)
                } label: {
                    Label("Apple Intelligence 与 ChatGPT 接入助手", systemImage: "apple.intelligence")
                }
            }
            #endif
            safetyNoticeSection
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("MitM 与脚本模块")
        .platformInlineTitle()
        .onAppear {
            mitm.refreshCAStatus()
        }
        .sheet(isPresented: $showingImportSheet) {
            ModulePasteImportSheet { raw in
                let parsed = ModuleParser.parse(raw)
                pendingImportReview = PendingModuleReview(rawContent: raw, sourceURL: nil, parsed: parsed)
            }
        }
        .sheet(item: $pendingImportReview) { review in
            ModuleImportSecurityReviewSheet(review: review) {
                _ = mitm.importModule(rawContent: review.rawContent, sourceURL: review.sourceURL, enabled: true)
                vpn.showToast("已导入模块「\(review.parsed.name)」", isSuccess: true)
            }
        }
        .sheet(item: $editingArgumentsModule) { module in
            ModuleArgumentsEditorSheet(module: module) { updatedArgs in
                mitm.updateModuleArguments(module.id, arguments: updatedArgs)
                vpn.showToast("已更新模块参数", isSuccess: true)
            }
        }
        .alert("从 URL 导入模块", isPresented: $showingURLAlert) {
            TextField("https://example.com/module.sgmodule", text: $importURLText)
                #if !os(macOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            Button("取消", role: .cancel) {}
            Button("拉取并预览") {
                Task { await fetchModuleFromURL() }
            }
        } message: {
            Text("支持标准 .lcmodule 与 Surge .sgmodule 格式的 HTTPS 链接。")
        }
        .alert("提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Sections

    private var statusAndTogglesSection: some View {
        Section("状态与开关") {
            HStack(spacing: 12) {
                Image(systemName: mitm.caTrustStatus.isTrusted ? "checkmark.seal.fill" : "lock.shield")
                    .font(.title2)
                    .foregroundStyle(mitm.caTrustStatus.isTrusted ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mitm.caMetadata?.commonName ?? "未生成本地 Root CA")
                        .font(.platformCallout.weight(.medium))
                    Text(mitm.caTrustStatus.title)
                        .font(.platformCaption)
                        .foregroundStyle(mitm.caTrustStatus.isTrusted ? .green : .secondary)
                }
                Spacer()
                Button("刷新") {
                    mitm.refreshCAStatus()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, 2)

            Toggle("MitM 解密引擎", isOn: Binding(
                get: { mitm.configuration.enabled },
                set: { mitm.setEnabled($0) }
            ))
            .disabled(!mitm.certificateStore.hasRootCA)

            Toggle("HTTP 抓包记录（查看明文头与内容）", isOn: Binding(
                get: { mitm.configuration.captureTraffic },
                set: { mitm.setCaptureTraffic($0) }
            ))
            .disabled(!mitm.configuration.enabled)

            Toggle("证书固定（Pinning）失败自动熔断", isOn: Binding(
                get: { mitm.configuration.autoBypassPinning },
                set: { mitm.setAutoBypassPinning($0) }
            ))

            if let error = mitm.lastErrorMessage {
                Text(error)
                    .font(.platformCaption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var certificateAndHostnamesSection: some View {
        Section("证书与域名") {
            NavigationLink {
                MitMCertificateWizardView(vpn: vpn)
            } label: {
                LabeledContent("CA 证书管理与信任向导") {
                    Text(mitm.caTrustStatus.isTrusted ? "已受信任" : (mitm.caMetadata == nil ? "未生成" : "待信任"))
                        .foregroundStyle(mitm.caTrustStatus.isTrusted ? .green : .orange)
                }
            }

            NavigationLink {
                MitMHostnamesView(vpn: vpn)
            } label: {
                let activeCount = mitm.effectiveHostnames.filter { !$0.hasPrefix("-") }.count
                let bypassCount = mitm.configuration.pinningBypassedHosts.count
                LabeledContent("MitM 生效域名") {
                    Text(bypassCount > 0 ? "\(activeCount) 个 · 已熔断 \(bypassCount) 个" : "\(activeCount) 个")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modulesSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    importURLText = ""
                    showingURLAlert = true
                } label: {
                    Label("从 URL 导入", systemImage: "link.badge.plus")
                }
                .disabled(importingRemote)

                Spacer()

                Button {
                    showingImportSheet = true
                } label: {
                    Label("粘贴 / 新建模块", systemImage: "doc.badge.plus")
                }
            }
            .buttonStyle(.bordered)

            if importingRemote {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在拉取远程模块…")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }

            if mitm.modules.isEmpty {
                Text("尚未导入模块。支持导入 .lcmodule 与兼容的 Surge .sgmodule（含 [Rule]、[URL Rewrite]、[Header Rewrite]、[Map Local]、[Script] 与 [MITM]）。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(mitm.modules) { module in
                    moduleRow(module)
                }
            }
        } header: {
            Text("模块与规则（兼容 .sgmodule）")
        }
    }

    private func moduleRow(_ module: RewriteModule) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Toggle(isOn: Binding(
                    get: { module.enabled },
                    set: { mitm.setModuleEnabled(module.id, enabled: $0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(module.name)
                                .font(.platformCallout.weight(.medium))
                                .lineLimit(1)
                            if let version = module.version, !version.isEmpty {
                                Text("v\(version)")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                        if !module.description.isEmpty {
                            Text(module.description)
                                .font(.platformCaption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Text(moduleSummaryText(module.parsedSummary))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if !module.arguments.isEmpty {
                    Button("参数") {
                        editingArgumentsModule = module
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if module.sourceURL != nil {
                    Button {
                        Task { await refreshModule(module.id) }
                    } label: {
                        if refreshingModuleID == module.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("更新")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(refreshingModuleID != nil)
                }
                Button(role: .destructive) {
                    mitm.removeModule(module.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel("删除模块")
            }
        }
        .padding(.vertical, 3)
    }

    private var customRulesAndScriptsSection: some View {
        Section("自定义 Rewrite 与脚本") {
            NavigationLink {
                MitMCustomRewritesView(vpn: vpn)
            } label: {
                let total = mitm.customURLRewrites.count + mitm.customHeaderRewrites.count + mitm.customMapLocals.count
                LabeledContent("URL / Header / Map Local 规则") {
                    Text("\(total) 条")
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                MitMScriptEditorAndLogsView(vpn: vpn)
            } label: {
                LabeledContent("脚本编辑器与执行日志") {
                    Text("\(mitm.customScripts.count) 个脚本 · \(mitm.scriptLogs.count) 条日志")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var safetyNoticeSection: some View {
        Section("安全与内存说明") {
            Text("• Root CA 私钥严格使用 ThisDeviceOnly 存入本机钥匙串，绝不进入 iCloud 同步、备份或诊断导出。")
                .font(.platformCaption)
                .foregroundStyle(.secondary)
            Text("• 严禁配置通配符「*」全量解密；未命中白名单的流量零开销原生透传，SSE 流式输出零阻塞转发。")
                .font(.platformCaption)
                .foregroundStyle(.secondary)
            Toggle("跳过上游证书校验（仅调试用）", isOn: Binding(
                get: { mitm.configuration.skipServerCertVerify },
                set: { mitm.setSkipServerCertVerify($0) }
            ))
        }
    }

    // MARK: - Actions

    private func moduleSummaryText(_ summary: ParsedSummary) -> String {
        var parts: [String] = []
        if summary.ruleCount > 0 { parts.append("\(summary.ruleCount) 条分流") }
        let rewriteCount = summary.urlRewriteCount + summary.headerRewriteCount + summary.mapLocalCount
        if rewriteCount > 0 { parts.append("\(rewriteCount) 条改写") }
        if summary.scriptCount > 0 { parts.append("\(summary.scriptCount) 个脚本") }
        if summary.mitmHostCount > 0 { parts.append("\(summary.mitmHostCount) 个域名") }
        return parts.isEmpty ? "空模块" : parts.joined(separator: " · ")
    }

    private func fetchModuleFromURL() async {
        let trimmed = importURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            alertMessage = "请输入有效的 HTTPS 模块链接。"
            return
        }
        importingRemote = true
        defer { importingRemote = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                alertMessage = "下载失败（HTTP \(http.statusCode)）。"
                return
            }
            guard data.count <= 2 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
                alertMessage = "模块文件超过 2 MB 或不是有效文本。"
                return
            }
            let parsed = ModuleParser.parse(text)
            pendingImportReview = PendingModuleReview(rawContent: text, sourceURL: url, parsed: parsed)
        } catch {
            alertMessage = "拉取模块失败：\(error.localizedDescription)"
        }
    }

    private func refreshModule(_ id: UUID) async {
        refreshingModuleID = id
        defer { refreshingModuleID = nil }
        do {
            try await mitm.refreshModule(id)
            vpn.showToast("模块已更新", isSuccess: true)
        } catch {
            alertMessage = "更新模块失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - CA Certificate Management & Trust Wizard

struct MitMCertificateWizardView: View {
    @Environment(\.openURL) private var openURL
    let vpn: PrototypeVPN

    @State private var busy = false
    @State private var statusNote: String?
    @State private var showingDeleteConfirm = false
    @State private var exportedCERURL: URL?

    private var mitm: MitMService { vpn.mitm }

    var body: some View {
        PlatformGroupedContent {
            Section("当前证书状态") {
                if let meta = mitm.caMetadata {
                    LabeledContent("通用名 (CN)", value: meta.commonName)
                    LabeledContent("算法", value: "ECDSA P-256 (SHA-256)")
                    LabeledContent("有效期", value: "\(meta.validityDays) 天")
                    LabeledContent("信任状态") {
                        Text(mitm.caTrustStatus.title)
                            .foregroundStyle(mitm.caTrustStatus.isTrusted ? .green : .orange)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256 指纹")
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                        Text(meta.sha256Fingerprint)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                } else {
                    Text("尚未生成本机 Root CA。点击下方按钮在本机安全生成 ECDSA P-256 根证书（有效期 825 天，符合 Apple 信任规范）。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("操作步骤") {
                Button {
                    generateCA()
                } label: {
                    Label(mitm.caMetadata == nil ? "生成本地 Root CA" : "重新生成 Root CA", systemImage: "key.fill")
                }

                if mitm.caMetadata != nil {
                    #if os(macOS)
                    Button {
                        exportMacCertificate()
                    } label: {
                        Label("导出 CA 公钥证书 (.cer) 并在访达中显示", systemImage: "square.and.arrow.up")
                    }
                    #else
                    Button {
                        Task { await installProfileViaLocalServer() }
                    } label: {
                        Label("安装描述文件（通过 127.0.0.1 启动 Safari）", systemImage: "arrow.down.doc.fill")
                    }
                    .disabled(busy)
                    #endif

                    Button {
                        mitm.refreshCAStatus()
                        statusNote = mitm.caTrustStatus.isTrusted
                            ? "检测通过：系统已完全信任本地 Root CA，可开启 MitM 解密引擎。"
                            : "尚未完成完全信任：请核对下方信任步骤。"
                    } label: {
                        Label("检测系统信任状态", systemImage: "checkmark.shield")
                    }

                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("删除本地 Root CA 与私钥", systemImage: "trash")
                    }
                }

                if let statusNote {
                    Text(statusNote)
                        .font(.platformCaption)
                        .foregroundStyle(mitm.caTrustStatus.isTrusted ? .green : .orange)
                }
            }

            Section("系统信任指引") {
                #if os(macOS)
                Text("1. 点击上方按钮导出 LuckyClash-CA.cer 并双击导入「登录」钥匙串。")
                    .font(.platformCaption)
                Text("2. 打开「钥匙串访问」找到该证书，展开「信任」并将「使用此证书时」设为「始终信任」。")
                    .font(.platformCaption)
                Text("3. 返回本页点击「检测系统信任状态」确认绿色通过。")
                    .font(.platformCaption)
                #else
                Text("1. 点击「安装描述文件」，在 Safari 弹窗中允许下载配置描述文件（本地 127.0.0.1 服务 60 秒后自动关闭）。")
                    .font(.platformCaption)
                Text("2. 前往「设置 → 通用 → VPN 与设备管理」安装已下载的描述文件。")
                    .font(.platformCaption)
                Text("3. 前往「设置 → 通用 → 关于本机 → 证书信任设置」，开启对 LuckyClash Local CA 的完全信任。")
                    .font(.platformCaption)
                Text("4. 返回 LuckyClash 点击「检测系统信任状态」解锁 MitM。")
                    .font(.platformCaption)
                #endif
            }
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("CA 证书向导")
        .platformInlineTitle()
        .onDisappear {
            mitm.stopLocalProfileDownloadServer()
        }
        .alert("删除本地 Root CA？", isPresented: $showingDeleteConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                mitm.deleteRootCA()
                statusNote = "已删除本地 CA 与私钥，并关闭 MitM。"
            }
        } message: {
            Text("删除后已安装的系统描述文件将失效，重新启用 MitM 需重新生成并信任证书。")
        }
    }

    private func generateCA() {
        do {
            let meta = try mitm.generateRootCA()
            statusNote = "已生成 \(meta.commonName)，私钥已以 ThisDeviceOnly 存入本机钥匙串。"
        } catch {
            statusNote = "生成失败：\(error.localizedDescription)"
        }
    }

    #if !os(macOS)
    private func installProfileViaLocalServer() async {
        busy = true
        defer { busy = false }
        do {
            let url = try await mitm.startLocalProfileDownloadServer()
            statusNote = "临时本地服务已启动（60 秒后自动关闭），正在打开 Safari 下载描述文件…"
            openURL(url)
        } catch {
            statusNote = error.localizedDescription
        }
    }
    #endif

    #if os(macOS)
    private func exportMacCertificate() {
        do {
            let der = try mitm.certificateStore.exportCER()
            let dir = FileManager.default.temporaryDirectory
            let filename = "LuckyClash-CA-\(mitm.caMetadata?.fingerprintHex ?? "local").cer"
            let url = dir.appending(path: filename)
            try der.write(to: url, options: .atomic)
            exportedCERURL = url
            NSWorkspace.shared.activateFileViewerSelecting([url])
            statusNote = "已导出公钥证书到 \(url.lastPathComponent)（不包含私钥）。双击导入钥匙串并设为始终信任。"
        } catch {
            statusNote = error.localizedDescription
        }
    }
    #endif
}

// MARK: - MitM Hostnames & Pinning Guard Management

struct MitMHostnamesView: View {
    let vpn: PrototypeVPN

    @State private var newHostname = ""
    @State private var validationError: String?

    private var mitm: MitMService { vpn.mitm }

    var body: some View {
        PlatformGroupedContent {
            Section {
                HStack {
                    TextField("例如 api.example.com 或 -sub.example.com", text: $newHostname)
                        #if !os(macOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    Button("添加") {
                        addHost()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let validationError {
                    Text(validationError)
                        .font(.platformCaption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("添加白名单或排除域名")
            } footer: {
                Text("严格白名单模式：支持 *.domain.com 与排除前缀 -host，禁止配置全局通配符 \"*\"。")
            }

            Section("手动配置的域名（\(mitm.configuration.hostnames.count)）") {
                if mitm.configuration.hostnames.isEmpty {
                    Text("暂无手动域名，可在上方添加或通过启用模块自动注入。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mitm.configuration.hostnames, id: \.self) { host in
                        HStack {
                            Image(systemName: host.hasPrefix("-") ? "minus.circle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(host.hasPrefix("-") ? .orange : .green)
                            Text(host)
                                .font(.platformCallout.monospaced())
                            Spacer()
                            Button(role: .destructive) {
                                mitm.removeHostname(host)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section("Pinning 自动熔断列表（\(mitm.configuration.pinningBypassedHosts.count)）") {
                if mitm.configuration.pinningBypassedHosts.isEmpty {
                    Text("当客户端因证书固定拒绝握手（bad_certificate / unknown_ca）达到 2 次时，该域名会自动加入此处并恢复原生透传。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mitm.configuration.pinningBypassedHosts, id: \.self) { host in
                        HStack {
                            Image(systemName: "bolt.slash.fill")
                                .foregroundStyle(.orange)
                            Text(host)
                                .font(.platformCallout.monospaced())
                            Spacer()
                            Button("解除熔断") {
                                mitm.removePinningBypass(host: host)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }

            Section("内置高危保护域名（永久禁止 MitM）") {
                ForEach(PinningGuard.applePinnedProtectionHosts, id: \.self) { host in
                    HStack {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.secondary)
                        Text(host)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Text("含 Apple ID / iCloud / PCC 及主流网银支付域名共 \(PinningGuard.builtInProtectedPatterns.count) 项，受系统级保护不可解密。")
                    .font(.platformCaption)
                    .foregroundStyle(.secondary)
            }
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("MitM 域名白名单")
        .platformInlineTitle()
    }

    private func addHost() {
        let trimmed = newHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = mitm.addHostname(trimmed) {
            validationError = err
        } else {
            validationError = nil
            newHostname = ""
        }
    }
}

// MARK: - Custom Rewrite Rules Editor

struct MitMCustomRewritesView: View {
    let vpn: PrototypeVPN

    @State private var pattern = ""
    @State private var replacement = ""
    @State private var urlAction: ParsedRewriteRule.URLAction = .redirect302
    @State private var errorMsg: String?

    private var mitm: MitMService { vpn.mitm }

    var body: some View {
        PlatformGroupedContent {
            Section("新增自定义 URL Rewrite") {
                TextField("正则匹配（如 ^https://example\\.com/old）", text: $pattern)
                    #if !os(macOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                Picker("动作", selection: $urlAction) {
                    ForEach(ParsedRewriteRule.URLAction.allCases, id: \.self) { action in
                        Text(action.rawValue).tag(action)
                    }
                }
                if urlAction == .redirect302 || urlAction == .redirect307 || urlAction == .header {
                    TextField("替换目标 URL（支持 $1 捕获组）", text: $replacement)
                        #if !os(macOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                if let errorMsg {
                    Text(errorMsg).font(.platformCaption).foregroundStyle(.red)
                }
                Button("添加规则") {
                    guard !pattern.isEmpty, (try? NSRegularExpression(pattern: pattern)) != nil else {
                        errorMsg = "请输入有效的正则表达式。"
                        return
                    }
                    errorMsg = nil
                    mitm.addCustomURLRewrite(ParsedRewriteRule.URLRewrite(
                        pattern: pattern,
                        replacement: replacement.isEmpty ? "-" : replacement,
                        action: urlAction
                    ))
                    pattern = ""
                    replacement = ""
                }
                .buttonStyle(.borderedProminent)
            }

            Section("自定义 URL Rewrite（\(mitm.customURLRewrites.count)）") {
                if mitm.customURLRewrites.isEmpty {
                    Text("暂无自定义 URL Rewrite 规则。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mitm.customURLRewrites) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern).font(.caption.monospaced())
                                Text("\(rule.action.rawValue) → \(rule.replacement)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                mitm.removeCustomURLRewrite(rule.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("自定义 Rewrite")
        .platformInlineTitle()
    }
}

// MARK: - Script Editor, Dry-Run Runner & Logs

struct MitMScriptEditorAndLogsView: View {
    let vpn: PrototypeVPN

    @State private var scriptName = "custom-response"
    @State private var scriptType: ParsedScriptRule.ScriptType = .httpResponse
    @State private var pattern = "^https://api\\.example\\.com/v1/config"
    @State private var scriptCode = """
    // 支持 $request, $response, $argument, $environment, $persistentStore, $httpClient, $done
    let obj = {};
    try { obj = JSON.parse($response.body || "{}"); } catch (e) {}
    obj.rewritten_by = "LuckyClash";
    console.log("Rewrote response for", $request.url);
    $done({ body: JSON.stringify(obj) });
    """
    @State private var dryRunOutput: String?

    private var mitm: MitMService { vpn.mitm }

    var body: some View {
        PlatformGroupedContent {
            Section("脚本编辑器（JavaScriptCore 沙箱）") {
                TextField("脚本名称", text: $scriptName)
                Picker("脚本类型", selection: $scriptType) {
                    Text("http-request").tag(ParsedScriptRule.ScriptType.httpRequest)
                    Text("http-response").tag(ParsedScriptRule.ScriptType.httpResponse)
                    Text("generic（手动运行）").tag(ParsedScriptRule.ScriptType.generic)
                }
                if scriptType != .generic {
                    TextField("URL 正则", text: $pattern)
                        #if !os(macOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                TextEditor(text: $scriptCode)
                    .font(.caption.monospaced())
                    .frame(minHeight: 140)

                HStack {
                    Button("保存脚本") {
                        let rule = ParsedScriptRule(
                            name: scriptName.isEmpty ? "untitled" : scriptName,
                            type: scriptType,
                            pattern: pattern,
                            requiresBody: true,
                            inlineScript: scriptCode
                        )
                        mitm.saveCustomScript(rule)
                        vpn.showToast("已保存脚本「\(rule.name)」", isSuccess: true)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("沙箱试运行") {
                        runDryTest()
                    }
                    .buttonStyle(.bordered)
                }

                if let dryRunOutput {
                    Text(dryRunOutput)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("已保存自定义脚本（\(mitm.customScripts.count)）") {
                if mitm.customScripts.isEmpty {
                    Text("暂无自定义脚本。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mitm.customScripts) { script in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(script.name).font(.platformCallout.weight(.medium))
                                Text("\(script.type.rawValue) · \(script.pattern)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                mitm.removeCustomScript(script.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section {
                if mitm.scriptLogs.isEmpty {
                    Text("暂无脚本执行日志（所有输出均经 AIRedactor 自动脱敏）。")
                        .font(.platformCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mitm.scriptLogs.prefix(50)) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.timestamp, format: .dateTime.hour().minute().second())
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(entry.scriptName)
                                    .font(.caption2.weight(.semibold))
                                Text(entry.level.uppercased())
                                    .font(.caption2)
                                    .foregroundStyle(entry.level == "error" ? .red : .secondary)
                            }
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("脚本执行日志（\(mitm.scriptLogs.count)）")
                    Spacer()
                    if !mitm.scriptLogs.isEmpty {
                        Button("清空") { mitm.clearScriptLogs() }
                            .font(.caption)
                    }
                }
            }
        }
        #if !os(macOS)
        .platformGroupedList()
        #endif
        .navigationTitle("脚本与日志")
        .platformInlineTitle()
    }

    private func runDryTest() {
        let req = JSScriptRuntime.RequestContext(
            method: "GET",
            url: "https://api.example.com/v1/config",
            headers: ["Accept-Language": "zh-CN"]
        )
        let res: JSScriptRuntime.ExecutionResult
        switch scriptType {
        case .httpRequest:
            res = mitm.scriptRuntime.evaluateRequestScript(
                source: scriptCode,
                scriptName: scriptName,
                request: req
            )
        case .httpResponse:
            res = mitm.scriptRuntime.evaluateResponseScript(
                source: scriptCode,
                scriptName: scriptName,
                request: req,
                response: JSScriptRuntime.ResponseContext(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"region":"CN"}"#.utf8)
                )
            )
        case .generic:
            res = mitm.scriptRuntime.evaluateGenericScript(source: scriptCode, scriptName: scriptName)
        }
        mitm.appendScriptLogs(res.logs)
        if let err = res.error {
            dryRunOutput = "执行异常（已 Fail-Open）：\(err)"
        } else if let body = res.body, let text = String(data: body, encoding: .utf8) {
            dryRunOutput = "modified=\(res.modified)\nbody=\(text)"
        } else {
            dryRunOutput = "modified=\(res.modified)"
        }
    }
}

// MARK: - Supporting Import & Argument Sheets

private struct ModulePasteImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSubmit: (String) -> Void
    @State private var text = """
    #!name=示例：自定义地区与接口改写模块
    #!desc=演示 URL Rewrite、Header Rewrite 与 MITM 白名单
    #!version=1.0.0
    #!arguments=region:US

    [Header Rewrite]
    http-request ^https?://api\\.example\\.com/ header-replace Accept-Language "en-US,en;q=0.9"

    [Map Local]
    ^https?://api\\.example\\.com/v1/flags data-type=text data="{\\"region\\":\\"{{{region}}}\\"}" status-code=200 header="Content-Type: application/json"

    [MITM]
    hostname = %APPEND% api.example.com
    """

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("粘贴 .lcmodule 或 Surge .sgmodule 内容")
                    .font(.platformFootnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .padding(.horizontal)
            }
            .padding(.vertical)
            .navigationTitle("导入模块")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下一步") {
                        dismiss()
                        onSubmit(text)
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

private struct ModuleImportSecurityReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let review: MitMManagementView.PendingModuleReview
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("模块概览") {
                    LabeledContent("名称", value: review.parsed.name)
                    if let version = review.parsed.version {
                        LabeledContent("版本", value: version)
                    }
                    if !review.parsed.description.isEmpty {
                        Text(review.parsed.description)
                            .font(.platformCaption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("内容统计", value: "\(review.parsed.rules.count) 分流 · \(review.parsed.urlRewrites.count + review.parsed.headerRewrites.count + review.parsed.mapLocals.count) 改写 · \(review.parsed.scripts.count) 脚本")
                }

                if !review.parsed.mitm.hostnames.isEmpty {
                    Section("申请解密的 MitM 域名（请核对安全性）") {
                        ForEach(review.parsed.mitm.hostnames, id: \.self) { host in
                            Text(host).font(.caption.monospaced())
                        }
                    }
                }

                if !review.parsed.scripts.isEmpty {
                    Section("包含的 JavaScript 脚本") {
                        ForEach(review.parsed.scripts) { script in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(script.name).font(.platformCallout.weight(.medium))
                                Text(script.scriptPath ?? "内联脚本")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !review.parsed.warnings.isEmpty {
                    Section("安全与语法提示") {
                        ForEach(review.parsed.warnings, id: \.self) { warn in
                            Label(warn, systemImage: "exclamationmark.triangle.fill")
                                .font(.platformCaption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .navigationTitle("导入安全确认")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认导入") {
                        onConfirm()
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
    }
}

private struct ModuleArgumentsEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let module: RewriteModule
    let onSave: ([String: String]) -> Void
    @State private var draft: [String: String]

    init(module: RewriteModule, onSave: @escaping ([String: String]) -> Void) {
        self.module = module
        self.onSave = onSave
        _draft = State(initialValue: module.arguments)
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(draft.keys.sorted(), id: \.self) { key in
                    Section {
                        TextField(key, text: Binding(
                            get: { draft[key] ?? "" },
                            set: { draft[key] = $0 }
                        ))
                        #if !os(macOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    } header: {
                        Text(key)
                    } footer: {
                        if let desc = module.argumentDescriptions[key] {
                            Text(desc)
                        }
                    }
                }
            }
            .navigationTitle("模块参数")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }
}
