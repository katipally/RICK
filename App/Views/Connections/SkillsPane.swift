import AppKit
import RComputer
import RMCP
import SwiftUI

struct SkillsPane: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var pendingRemoval: String?

    var body: some View {
        SettingsSection("Skills", actionTitle: "Import…", action: chooseSkill) {
            Text("Rick reads relevant workflows automatically. You can also type $skill-name to select one. Built-in skills can be disabled; imported skills can be removed.")
                .settingsFootnote(.rickTextSecondary)
            ForEach(core.skillCatalog) { skill in
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    HStack(alignment: .top, spacing: RickSpacing.sm) {
                        SettingsToggle("\(skill.name)", footnote: "\(skill.description)", footnoteColor: .rickTextSecondary,
                                       isOn: Binding(get: { core.enabledSkills.contains(where: { $0.name == skill.name }) },
                                                     set: { enabled in report.perform { try await core.setSkillEnabled(skill.name, enabled) } }))
                        if let folder = skill.directory, DemoProcedure.exists(in: folder) {
                            Button { DemoSession.shared.replay(skill.name, core: core) } label: { Image(systemName: "play.circle") }
                                .buttonStyle(.rick(.ghost, size: .bare)).help("Replay \(skill.name)").accessibilityLabel("Replay \(skill.name)")
                        }
                        if skill.directory != nil {
                            Button { pendingRemoval = skill.name } label: { Image(systemName: "trash") }
                                .buttonStyle(.rick(.ghost, size: .bare)).help("Remove \(skill.name)").accessibilityLabel("Remove \(skill.name)")
                        }
                    }
                    ForEach(skill.mcp, id: \.server) { SkillMCPRow(dependency: $0, status: core.dependencyStatus[$0.server] ?? .configured) }
                }
            }
            HStack {
                Button("Open skills folder") {
                    let url = core.skillLibrary.directory
                    do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); NSWorkspace.shared.open(url) }
                    catch { report.fail(error) }
                }
                Button("Refresh") { Task { await core.refreshSkills() } }
            }.font(.rickCaption)
            Text("Import a folder containing SKILL.md or select SKILL.md itself. Text references are supported; scripts are not run automatically.").settingsFootnote()
            teach
        }
        .task { await core.refreshSkills() }
        .holdsNotchOpen(pendingRemoval != nil)
        .confirmationDialog("Remove this imported skill?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            if let name = pendingRemoval { Button("Remove \(name)", role: .destructive) { report.perform { try await core.removeSkill(name) }; pendingRemoval = nil } }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }
    }

    @ViewBuilder private var teach: some View {
        let demo = DemoSession.shared
        SettingsRow("Teach Rick a task", footnote: "Do a task once while Rick watches. It drafts a skill you can read, change and save.") {
            Button(demo.isRecording ? LocalizedStringKey("Stop recording") : "Teach Rick a task", systemImage: demo.isRecording ? "stop.circle" : "record.circle") { demo.toggle(core: core) }
                .accessibilityHint("Rick watches you do a task once, then drafts a skill you can review")
        }
        if let problem = demo.error { StatusLabel(text: "\(problem)", tone: .error) }
    }

    private func chooseSkill() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a skill folder or its SKILL.md file.")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do { try await core.importSkill(url); report.dismiss() } catch { report.fail(error) }
            }
        }
    }
}

private struct SkillMCPRow: View {
    let dependency: MCPDependency
    let status: MCPDependencyStatus

    private var label: String {
        switch status {
        case .configured: String(localized: "configured", comment: "MCP dependency status")
        case .connected: String(localized: "connected", comment: "MCP dependency status")
        case .missing: String(localized: "missing from mcp.json", comment: "MCP dependency status")
        case .disabled: String(localized: "disabled", comment: "MCP dependency status")
        case .error(let reason): String(localized: "error: \(reason)", comment: "MCP dependency status")
        }
    }
    private var tone: SettingsTone {
        switch status {
        case .connected: .success
        case .configured: .neutral
        case .disabled: .warning
        case .missing, .error: .error
        }
    }

    var body: some View {
        let tools = dependency.tools.isEmpty ? "" : " (\(dependency.tools.joined(separator: ", ")))"
        StatusLabel(text: "MCP \(dependency.server)\(tools): \(label)", tone: tone)
    }
}
