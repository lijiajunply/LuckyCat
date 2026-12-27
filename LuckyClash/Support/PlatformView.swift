import SwiftUI

// These adapters retain the existing iOS behavior and use desktop-native defaults on Mac.
enum PlatformKeyboard { case URL, numberPad }
enum PlatformCapitalization { case never, characters }
extension View {
    @ViewBuilder func platformKeyboardType(_ type: PlatformKeyboard) -> some View {
        #if os(macOS)
        self
        #else
        keyboardType(type == .URL ? .URL : .numberPad)
        #endif
    }
    @ViewBuilder func platformAutocapitalization(_ value: PlatformCapitalization) -> some View {
        #if os(macOS)
        self
        #else
        textInputAutocapitalization(value == .never ? .never : .characters)
        #endif
    }
    @ViewBuilder func platformInlineTitle() -> some View {
        #if os(macOS)
        self
        #else
        navigationBarTitleDisplayMode(.inline)
        #endif
    }
    @ViewBuilder func platformGroupedList() -> some View {
        #if os(macOS)
        listStyle(.inset)
        #else
        listStyle(.insetGrouped)
        #endif
    }
}
extension ToolbarItemPlacement {
    static var platformTrailing: Self {
        #if os(macOS)
        .primaryAction
        #else
        .topBarTrailing
        #endif
    }
    static var platformLeading: Self {
        #if os(macOS)
        .navigation
        #else
        .topBarLeading
        #endif
    }
}

// Shared screens follow the System Settings text scale on Mac and Dynamic Type on iOS.
extension Font {
    static var platformBody: Font {
        #if os(macOS)
        .system(size: 13)
        #else
        .body
        #endif
    }
    static var platformCallout: Font {
        #if os(macOS)
        .system(size: 12)
        #else
        .callout
        #endif
    }
    static var platformFootnote: Font {
        #if os(macOS)
        .system(size: 11)
        #else
        .footnote
        #endif
    }
    static var platformCaption: Font {
        #if os(macOS)
        .system(size: 11)
        #else
        .caption
        #endif
    }
    static var platformCaption2: Font {
        #if os(macOS)
        .system(size: 10)
        #else
        .caption2
        #endif
    }
}

/// macOS uses the same inset, grouped forms as System Settings.
/// Keeping the content shared preserves the existing actions and iOS list behavior.
struct PlatformGroupedContent<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        #if os(macOS)
        Form(content: content)
            .platformGroupedForm()
        #else
        List(content: content)
        #endif
    }
}

extension View {
    @ViewBuilder func platformGroupedForm() -> some View {
        #if os(macOS)
        self
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor))
        #else
        self
        #endif
    }

    @ViewBuilder func platformSheetForm() -> some View {
        #if os(macOS)
        self
            .formStyle(.grouped)
        #else
        self
        #endif
    }

    @ViewBuilder func platformPresentationSheet() -> some View {
        #if os(macOS)
        self
        #else
        self
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        #endif
    }
}
