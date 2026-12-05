import AppIntents
import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
private struct VPNControlProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        let status = VPNWidgetStatus.snapshot()?.status(at: .now)
        return status == .connected || status == .connecting
    }
}

@available(iOS 18.0, *)
struct VPNControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: VPNWidgetStatus.controlKind, provider: VPNControlProvider()) { isOn in
            ControlWidgetToggle("LuckyClash", isOn: isOn, action: SetVPNControlIntent()) { active in
                Label(active ? "开启" : "关闭", systemImage: active ? "checkmark.shield.fill" : "shield.slash")
            }
        }
        .displayName("VPN 连接")
        .description("直接开启或关闭 VPN，无需打开 LuckyClash。")
    }
}
