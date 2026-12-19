import AppKit
import RComputer
import RMCP
import SwiftUI

struct SkillsPane: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @Environment(\.notchHost) private var host
    @State private var pendingRemoval: String?
    @State private var routeToRemove: LearnedRoute?
    @State private var confirmingRemoveRoutes = false
    @State private var learned: [LearnedRoute] = []
    @State private var archived: [RickSkill] = []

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
                Button("Refresh") { Task { await core.refreshSkills(); archived = await core.skillLibrary.archived() } }
            }.font(.rickCaption)
            Text("Import a folder containing SKILL.md or select SKILL.md itself. Text references are supported; scripts are not run automatically.").settingsFootnote()
            archivedSkills
            teach
            learnedRoutes
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            importSkill(at: url)
            return true
        }
        .taskAfterSwap(id: true) { await core.refreshSkills(); learned = core.routes.all(); archived = await core.skillLibrary.archived() }
        .heldConfirmationDialog("Remove this imported skill?", item: $pendingRemoval) { name in
            Button("Remove \(name)", role: .destructive) { report.perform { try await core.removeSkill(name) } }
            Button("Cancel", role: .cancel) {}
        }
        .heldConfirmationDialog("Remove all learned routes?", isPresented: $confirmingRemoveRoutes) {
            Button("Remove all", role: .destructive) { core.routes.removeAll(); learned = core.routes.all() }
        } message: { Text("Rick will no longer offer the steps it learned. This cannot be undone.") }
        .heldConfirmationDialog("Remove this learned route?", item: $routeToRemove) { route in
            Button("Remove route", role: .destructive) { core.routes.remove(id: route.id); learned = core.routes.all() }
        } message: { route in Text("Rick will no longer offer the steps for “\(route.goal)”. This cannot be undone.") }
    }

    @ViewBuilder private var archivedSkills: some View {
        if !archived.isEmpty {
            Text("Archived skills: when Rick learns past \(SkillLibrary.maxLearned), it archives the learned skill it read least recently. Archived skills are not used until restored.").settingsFootnote()
            ForEach(archived) { skill in
                SettingsRow("\(skill.name)", footnote: "\(skill.description)") {
                    Button("Restore") {
                        report.perform {
                            try await core.skillLibrary.restore(skill)
                            await core.refreshSkills()
                            archived = await core.skillLibrary.archived()
                        }
                    }.accessibilityLabel("Restore \(skill.name)")
                }
            }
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

    @ViewBuilder private var learnedRoutes: some View {
        SettingsRow("Learned routes", footnote: "After a task Rick finished and checked, it saves the route and offers it when a similar goal comes back. Text you typed is not kept. Remove one to forget it.") {
            if !learned.isEmpty { Button("Remove all", role: .destructive) { confirmingRemoveRoutes = true } }
        }
        ForEach(learned) { route in
            SettingsRow("\(route.goal)", footnote: "\(route.apps.joined(separator: ", ")) · \(route.steps.count) steps\(route.demoted ? " · stopped working, no longer offered" : "")") {
                Button(role: .destructive) { routeToRemove = route } label: { Image(systemName: "trash") }
                    .buttonStyle(.rick(.ghost, size: .bare)).help("Remove this route").accessibilityLabel("Remove learned route \(route.goal)")
            }
        }
    }

    private func chooseSkill() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a skill folder or its SKILL.md file.")
        panel.present(holding: host) { response in
            guard response == .OK, let url = panel.url else { return }
            importSkill(at: url)
        }
    }

    private func importSkill(at url: URL) {
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do { try await core.importSkill(url); report.dismiss() } catch { report.fail(error) }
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
        case .needsSignIn: String(localized: "needs sign-in", comment: "MCP dependency status")
        case .error(let reason): String(localized: "error: \(reason)", comment: "MCP dependency status")
        }
    }
    private var tone: RickTone {
        switch status {
        case .connected: .success
        case .configured: .neutral
        case .disabled, .needsSignIn: .warning
        case .missing, .error: .error
        }
    }

    var body: some View {
        let tools = dependency.tools.isEmpty ? "" : " (\(dependency.tools.joined(separator: ", ")))"
        StatusLabel(text: "MCP \(dependency.server)\(tools): \(label)", tone: tone)
    }
}
