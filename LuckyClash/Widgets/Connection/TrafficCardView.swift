import SwiftUI
import Charts

struct TrafficCardView: View {
    let vpn: PrototypeVPN
    @AppStorage(TunnelNetworkOptions.statisticsProxyOnly) private var proxyOnly = false
    @State private var applyingScope = false
    @State private var scopeError: String?

    private var network: NetworkStore { vpn.network }

    private var history: [NetworkStore.RateSample] {
        network.rateHistory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("流量", systemImage: "waveform.path.ecg")
                .font(.headline)
                .labelStyle(.titleAndIcon)

            HStack(alignment: .top, spacing: 20) {
                metric("上传", symbol: "arrow.up", color: .green,
                       rate: network.uploadRate, total: network.uploadTotal)
                metric("下载", symbol: "arrow.down", color: .blue,
                       rate: network.downloadRate, total: network.downloadTotal)
            }

            trafficChart

            Picker("流量统计范围", selection: Binding(get: { proxyOnly }, set: changeScope)) {
                Text("仅代理").tag(true)
                Text("全部").tag(false)
            }
            .pickerStyle(.segmented)
            .disabled(applyingScope)
            .accessibilityLabel("流量统计范围")
            .accessibilityIdentifier("traffic-scope")
        }
        .padding(16)
        .background {
            #if os(macOS)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
            #else
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.background)
            #endif
        }
        #if os(macOS)
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        }
        #endif
        .accessibilityIdentifier("traffic-card")
        .onChange(of: proxyOnly) { _, _ in network.resetRateHistory() }
        .alert("无法切换统计范围", isPresented: Binding(
            get: { scopeError != nil }, set: { if !$0 { scopeError = nil } }
        )) {
            Button("好", role: .cancel) { scopeError = nil }
        } message: {
            Text(scopeError ?? "")
        }
    }

    private func changeScope(_ value: Bool) {
        guard value != proxyOnly, !applyingScope else { return }
        applyingScope = true
        Task {
            defer { applyingScope = false }
            do {
                if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
                    try await vpn.live.setOnlyStatisticsProxy(value)
                }
                proxyOnly = value
            } catch {
                scopeError = error.localizedDescription
            }
        }
    }

    private func metric(_ title: String, symbol: String, color: Color,
                        rate: Int64, total: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(color)
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(Self.rateText(rate))
                .font(.system(.title2, design: .default, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("\(VPNStatusText.bytes(total)) 累计")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var trafficChart: some View {
        let end = history.last?.date ?? .now
        let start = end.addingTimeInterval(-59)
        let peak = history.reduce(Int64(0)) { max($0, $1.upload, $1.download) }
        return Chart {
            // Keep the baseline visible while the first samples arrive.
            RuleMark(y: .value("零速率", 0))
                .foregroundStyle(.green.opacity(0.45))
                .lineStyle(StrokeStyle(lineWidth: 1))
            ForEach(history) { sample in
                AreaMark(x: .value("时间", sample.date),
                         yStart: .value("零", 0), yEnd: .value("下载", sample.download),
                         series: .value("方向", "下载"))
                    .foregroundStyle(LinearGradient(colors: [.blue.opacity(0.18), .blue.opacity(0.01)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("时间", sample.date), y: .value("下载", sample.download),
                         series: .value("方向", "下载"))
                    .foregroundStyle(.blue)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                LineMark(x: .value("时间", sample.date), y: .value("上传", sample.upload),
                         series: .value("方向", "上传"))
                    .foregroundStyle(.green)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
        }
        .chartXScale(domain: start...end)
        .chartYScale(domain: 0...max(1, Double(peak) * 1.15))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: 52)
        .accessibilityLabel("最近一分钟的上传与下载速率，绿色为上传，蓝色为下载")
    }

    private static func rateText(_ bytes: Int64) -> String {
        let bits = Double(max(0, bytes)) * 8
        let units = ["Kbps", "Mbps", "Gbps", "Tbps"]
        var value = bits / 1_000
        var index = 0
        while value >= 1_000, index < units.count - 1 {
            value /= 1_000
            index += 1
        }
        let number = value.formatted(.number.precision(.fractionLength(value == 0 ? 0 : 1)))
        return "\(number) \(units[index])"
    }
}

#if DEBUG
#Preview("流量") {
    TrafficCardView(vpn: .previewNetwork())
        .padding()
        .background(.gray.opacity(0.1))
}
#endif
