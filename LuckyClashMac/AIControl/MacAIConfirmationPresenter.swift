#if os(macOS)
import AppKit
import Foundation

@MainActor
enum MacAIConfirmationPresenter {
    static func confirm(_ request: AIControlConfirmationRequest) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = request.riskLevel == .persistent ? .warning : .informational
        alert.messageText = "AI 请求：\(request.title)"
        var details = [
            "来源：\(request.source.displayTitle)" + (request.clientInfo.map { " (\($0))" } ?? ""),
            "工具：\(request.tool) [\(request.riskLevel.displayTitle)]",
            "",
            request.summary
        ]
        if !request.diffLines.isEmpty {
            details.append("")
            details.append("变更详情：")
            details.append(contentsOf: request.diffLines.prefix(12))
            if request.diffLines.count > 12 {
                details.append("… 其余 \(request.diffLines.count - 12) 项")
            }
        }
        alert.informativeText = details.joined(separator: "\n")
        alert.addButton(withTitle: "允许本次")
        alert.addButton(withTitle: "拒绝")

        let response = alert.runModal()
        return response == .alertFirstButtonReturn
    }
}
#endif
