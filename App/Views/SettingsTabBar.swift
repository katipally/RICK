import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, brain, voice, privacy, skills

    var id: String { rawValue }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var label: String {
        switch self {
        case .general: String(localized: "General", comment: "Settings tab")
        case .brain: String(localized: "Brain", comment: "Settings tab")
        case .voice: String(localized: "Voice", comment: "Settings tab")
        case .privacy: String(localized: "Privacy", comment: "Settings tab")
        case .skills: String(localized: "Skills", comment: "Settings tab")
        }
    }

    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .brain: "brain"
        case .voice: "mic"
        case .privacy: "lock.shield"
        case .skills: "puzzlepiece.extension"
        }
    }

    /// The tab `step` places away, stopping at either end.
    func moved(by step: Int) -> SettingsTab {
        Self.allCases[min(max(index + step, 0), Self.allCases.count - 1)]
    }
}

/// Every tab with its label in a glass track. When the labels do not all fit, only the selected tab keeps its label.
struct SettingsTabBar: View {
    let selection: SettingsTab
    let onSelect: @MainActor @Sendable (SettingsTab) -> Void

    var body: some View {
        RickTabs(SettingsTab.allCases.map { RickTabItem($0, $0.label, systemImage: $0.symbol) },
                 selection: Binding(get: { selection }, set: onSelect), style: .bar)
    }
}
