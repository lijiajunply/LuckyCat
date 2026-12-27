import AppKit
import SwiftUI

/// Shared native macOS surface primitives so Connection, Profiles, Network,
/// and Settings share one calm, cohesive desktop visual language.
enum MacSurface {
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let cardFill = Color(nsColor: .controlBackgroundColor)
    static let subtleFill = Color.primary.opacity(0.04)
    static let hoverFill = Color.primary.opacity(0.055)
    static let border = Color.primary.opacity(0.09)
    static let cardRadius: CGFloat = 12
    static let itemRadius: CGFloat = 8
}

struct MacCard<Content: View>: View {
    var padding: CGFloat = 16
    var highlighted = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                MacSurface.cardFill,
                in: RoundedRectangle(cornerRadius: MacSurface.cardRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: MacSurface.cardRadius, style: .continuous)
                    .strokeBorder(
                        highlighted ? Color.accentColor.opacity(0.75) : MacSurface.border,
                        lineWidth: highlighted ? 1.5 : 1
                    )
            }
    }
}

struct MacSectionHeader<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var accessory: () -> Accessory

    init(_ title: String, subtitle: String? = nil, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            accessory()
        }
    }
}

struct MacHoverRowModifier: ViewModifier {
    var isSelected = false
    var cornerRadius: CGFloat = MacSurface.itemRadius
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.11)
                            : (isHovering ? MacSurface.hoverFill : Color.clear)
                    )
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1)
                }
            }
            .onHover { isHovering = $0 }
    }
}

extension View {
    func macHoverRow(selected: Bool = false, cornerRadius: CGFloat = MacSurface.itemRadius) -> some View {
        modifier(MacHoverRowModifier(isSelected: selected, cornerRadius: cornerRadius))
    }
}

struct MacPillBadge: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }
}
