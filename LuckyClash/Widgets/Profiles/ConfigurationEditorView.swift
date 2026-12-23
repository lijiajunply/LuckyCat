import SwiftUI

struct ConfigurationEditorView: View {
    let vpn: PrototypeVPN
    let profileID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var original = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("配置可能包含节点密码。保存时检查语法和基本结构；内核在应用时验证完整配置。订阅更新会覆盖修改。")
                .font(.platformFootnote).foregroundStyle(.secondary).padding(.horizontal)
            if vpn.library.profiles.first(where: { $0.id == profileID })?.customRecipe != nil {
                Text("直接保存 YAML 会移除可视化编辑信息；如需保留，请使用自定义配置编辑器。")
                    .font(.platformFootnote).foregroundStyle(.orange).padding(.horizontal)
            }
            if let error {
                Text(error).font(.platformFootnote).foregroundStyle(.red).padding(.horizontal)
            }
            TextEditor(text: $text)
                .font(.platformBody.monospaced())
                .platformAutocapitalization(.never).autocorrectionDisabled()
                .disabled(saving)
        }
        .navigationTitle("编辑配置")
        .platformInlineTitle()
        .toolbar {
            Button("保存") {
                guard let profile = vpn.library.profiles.first(where: { $0.id == profileID }) else { return }
                saving = true
                Task {
                    if await vpn.saveConfiguration(text, for: profile) { dismiss() }
                    else { error = vpn.message ?? "无法保存配置。" }
                    saving = false
                }
            }
            .disabled(text == original || text.isEmpty || saving || !vpn.canUpdateProfile(profileID))
        }
        .task {
            do {
                guard let profile = vpn.library.profiles.first(where: { $0.id == profileID }) else { return }
                text = try await vpn.configurationText(for: profile)
                original = text
            } catch { self.error = error.localizedDescription }
        }
    }
}
