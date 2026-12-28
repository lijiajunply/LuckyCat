import AppKit
import Foundation

enum MenuBarSpeedStyle: String, CaseIterable, Identifiable, Sendable {
    case stacked
    case inline

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stacked: "双行紧凑"
        case .inline: "单行总速率"
        }
    }
}

enum MenuBarSpeedPreferences {
    static let showSpeedKey = "macMenuBarShowSpeed"
    static let styleKey = "macMenuBarSpeedStyle"
    static let defaultShowSpeed = false
    static let defaultStyle = MenuBarSpeedStyle.stacked.rawValue
}

nonisolated enum MenuBarSpeedFormatter {
    /// Formats a byte/sec rate into a compact fixed-style token without jitter:
    /// - `< 1024 B/s` → `0K`
    /// - `1 KB/s ..< 1 MB/s` → integer `K` (e.g. `512K`)
    /// - `1 MB/s ..< 100 MB/s` → 1 decimal `M` (e.g. `2.4M`)
    /// - `>= 100 MB/s` → integer `M` (e.g. `128M`)
    static func compactRate(_ bytesPerSecond: Int64) -> String {
        let clamped = max(0, bytesPerSecond)
        let kilobytes = Double(clamped) / 1024.0
        if clamped < 1024 {
            return "0K"
        }
        let megabytes = kilobytes / 1024.0
        if megabytes < 1.0 {
            return "\(Int(kilobytes.rounded(.down)))K"
        }
        if megabytes < 100.0 {
            return String(format: "%.1fM", megabytes)
        }
        return "\(Int(megabytes.rounded(.down)))M"
    }

    static func stackedLines(upload: Int64, download: Int64) -> (up: String, down: String) {
        ("↑\(compactRate(upload))", "↓\(compactRate(download))")
    }

    static func inlineText(upload: Int64, download: Int64) -> String {
        let total = max(0, upload) + max(0, download)
        return "\(compactRate(total))/s"
    }
}

@MainActor
final class MenuBarSpeedRenderer {
    static let shared = MenuBarSpeedRenderer()

    private var cachedKey: String?
    private var cachedImage: NSImage?

    func stackedImage(upload: Int64, download: Int64) -> NSImage {
        let lines = MenuBarSpeedFormatter.stackedLines(upload: upload, download: download)
        let key = "\(lines.up)|\(lines.down)"
        if key == cachedKey, let cachedImage {
            return cachedImage
        }
        let image = Self.renderStackedImage(up: lines.up, down: lines.down)
        cachedKey = key
        cachedImage = image
        return image
    }

    static func renderStackedImage(up: String, down: String) -> NSImage {
        let size = NSSize(width: 48, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .right
            paragraph.lineBreakMode = .byClipping

            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]

            let topRect = NSRect(x: 0, y: 11, width: rect.width - 1, height: 10)
            let bottomRect = NSRect(x: 0, y: 1, width: rect.width - 1, height: 10)
            (up as NSString).draw(in: topRect, withAttributes: attributes)
            (down as NSString).draw(in: bottomRect, withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        return image
    }
}
