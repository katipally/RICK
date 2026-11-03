import SwiftUI

/// File search in Settings: Spotlight finds the files, and this holds the choice that governs it.
struct FileSearchSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        SettingsToggle("Search inside files",
                       footnote: "Files are found with Spotlight, so Rick keeps no index of its own. This also finds files by the words inside them. Spotlight skips what you excluded in System Settings, and Rick never shows credential folders.",
                       isOn: Binding(get: { core.settingsFile.value.searchInsideFiles }, set: { value in report.attempt { try core.setSearchInsideFiles(value) } }))
    }
}
