import SwiftUI

enum ConnectionsSection: String, CaseIterable, Identifiable {
    case apps, mcp, skills, telegram
    var id: String { rawValue }

    var label: String {
        switch self {
        case .apps: String(localized: "Apps")
        case .mcp: String(localized: "MCP")
        case .skills: String(localized: "Skills")
        case .telegram: String(localized: "Telegram")
        }
    }
}

/// The Connections tab: the apps Rick may control, the MCP servers it can call, the skills it can use, and the Telegram bot it answers on.
struct ConnectionsTabView: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    @State private var report = SettingsReport()
    @State private var section = ConnectionsSection.apps

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSegmented(label: "Connections section", options: ConnectionsSection.allCases, selection: $section, title: \.label)
            SettingsBanner(report: report)
            switch section {
            case .apps: AppsPane(core: core)
            case .mcp: SettingsPage { MCPPane(core: core, draft: draft) }
            case .skills: SettingsPage { SkillsPane(core: core) }
            case .telegram: TelegramPane(core: core)
            }
        }
        .toggleStyle(RickToggleStyle())
        .environment(\.settingsReport, report)
        .onChange(of: core.extensionError, initial: true) { if let message = core.extensionError { report.fail(message); core.extensionError = nil } }
    }
}
