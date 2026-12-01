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
