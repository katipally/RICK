import SwiftUI

enum AppearanceChoice: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    static let storageKey = "rick.appearance"

    var id: String { rawValue }

    /// Nil follows the system.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum AccentChoice: String, CaseIterable, Identifiable, Sendable {
    case blue, indigo, green, orange, pink

    static let storageKey = "rick.accent"

    var id: String { rawValue }

    /// Nil keeps the app's own accent, the `AccentColor` asset that `Color.rickAccent` reads. Each other choice is a color set that carries white text at 4.5:1 or better.
    var color: Color? {
        switch self {
        case .blue: nil
        case .indigo: Color("AccentIndigo")
        case .green: Color("AccentGreen")
        case .orange: Color("AccentOrange")
        case .pink: Color("AccentPink")
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .green: "Green"
        case .orange: "Orange"
        case .pink: "Pink"
        }
    }
}

extension View {
    /// Applies the device's appearance and accent choice. Both are presentation, kept per device in `UserDefaults` and never synced.
    func rickAppearance() -> some View { modifier(RickAppearance()) }
}

private struct RickAppearance: ViewModifier {
    @AppStorage(AppearanceChoice.storageKey) private var appearance = AppearanceChoice.system
    @AppStorage(AccentChoice.storageKey) private var accent = AccentChoice.blue

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(appearance.colorScheme)
            .tint(accent.color)
    }
}
