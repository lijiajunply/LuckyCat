import SwiftUI

struct PasteConfiguration: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var name: String
    @State private var text = ""
    @State private var error: String?
    @State private var parsing = false
    let parse: (String) async -> String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("配置名称（可选）", text: $name)
                        .platformAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("paste-name")
                } footer: {
                    Text("留空时使用默认名称。")
                }
                TextEditor(text: $text)
                    .font(.platformBody.monospaced())
                    .autocorrectionDisabled()
                    .platformAutocapitalization(.never)
                    .frame(minHeight: 200)
                    .accessibilityLabel("配置内容")
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .platformSheetForm()
            .navigationTitle("粘贴配置")
            // The preview opens on dismissal, so the result has to be ready.
            .interactiveDismissDisabled(parsing)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(parsing) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("预览") {
                        parsing = true
                        Task {
                            error = await parse(text)
                            parsing = false
                            if error == nil { dismiss() }
                        }
                    }
                    .disabled(text.isEmpty || parsing)
                }
            }
        }
    }
}

#if DEBUG
#Preview("粘贴配置") {
    PasteConfiguration(name: .constant("")) { _ in nil }
}
#endif
