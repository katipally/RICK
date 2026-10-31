import AppKit
import RChat
import RModels
import SwiftUI

/// Unsaved edits, held by whoever shows Settings so a tab switch does not discard them.
@MainActor @Observable
final class SettingsDraft {
    var instructions = ""
    /// What the editor last matched on disk; any difference is an unsaved edit.
    var syncedInstructions = ""
    var instructionsChangedOnDisk = false
    var mcpJSON = ""
    var showMCPImport = false

    func sync(_ text: String) {
        instructions = text; syncedInstructions = text; instructionsChangedOnDisk = false
    }
    /// Takes the on-disk text unless that would overwrite an unsaved edit.
    func reconcile(_ latest: String) {
        if instructions == syncedInstructions || instructions == latest { sync(latest) }
        else if latest != syncedInstructions { instructionsChangedOnDisk = true }
    }
}

struct SettingsView: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    var chat: ChatStore?
    var onTaskResume: () -> Void = {}
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Rick Settings").font(.rickTitle)
                    Spacer()
                    Text("macOS 27+").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    RickSectionHeader(title: "Apple Intelligence", actionTitle: "Check again") { core.refreshModelStatus() }
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "apple.intelligence").font(.system(size: 22)).foregroundStyle(Color.rickAccent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(core.modelName).font(.rickRow)
                            Text(core.modelStatus.title).font(.rickCaption)
                                .foregroundStyle(core.modelStatus.isAvailable ? Color.rickSuccess : Color.rickWarning)
                            Text(core.modelStatus.detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                            if core.modelStatus.isAvailable {
                                Text(core.supportsImages ? "Native image input supported" : "Text input supported; image input unavailable")
                                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                            }
                            if let size = core.contextSize {
                                Text("Context window: \(size.formatted()) tokens").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                            }
                        }
                        Spacer(minLength: 0)
                    }.padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Color.rickSurface))
                    if !core.modelStatus.isAvailable {
                        Button("Open Apple Intelligence Settings") { openAppleIntelligenceSettings() }
                    }
                    Text("AI inference runs on this Mac. Rick has no cloud model, API key, or provider account.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
                if let message = error ?? core.configError { Text(message).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
                ModelsSettingsView(core: core)
                ExtensionsSettingsView(core: core, draft: draft)
                PermissionsSettingsView()
                AgentTasksView(journal: core.taskJournal, canResume: chat?.canResumeTask == true) { record in
                    chat?.resumeTask(record)
                    onTaskResume()
                }
                VStack(alignment: .leading, spacing: 12) {
                    RickSectionHeader(title: "Chat preferences")
                    Picker("New conversation after", selection: Binding(get: { core.sessionGapMinutes }, set: { value in
                        perform { try await core.setSessionGap(value) }
                    })) {
                        ForEach([5, 15, 30, 60, 240], id: \.self) { Text("\($0) minutes of inactivity").tag($0) }
                    }
                    Picker("Reply token budget", selection: Binding(get: { core.maxReplyTokens }, set: { value in
                        perform { try await core.setReplyTokens(value) }
                    })) {
                        ForEach([128, 256, 512, 1024, 2048], id: \.self) { Text("\($0)").tag($0) }
                    }
                    Text("The reply budget is capped to fit the model’s context window. Long chats use recent turns; the full conversation remains in History.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                    Text("Custom instructions").font(.rickRow)
                    TextEditor(text: $draft.instructions).font(.rickBody).frame(height: 90)
                        .scrollContentBackground(.hidden).padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.rickSurface))
                    if draft.instructionsChangedOnDisk {
                        HStack {
                            Label("Changed on disk.", systemImage: "info.circle")
                                .font(.rickFootnote).foregroundStyle(Color.rickWarning)
                            Spacer()
                            Button("Reload") { draft.sync(core.customInstructions) }
                        }
                    }
                    HStack {
                        Text("Applied to new messages.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        Spacer()
                        Button("Save instructions") { perform { try await core.setInstructions(draft.instructions) } }
                            .disabled(draft.instructions == core.customInstructions)
                    }
                    HStack {
                        Button("Open ~/.rick in Finder") { NSWorkspace.shared.open(core.home.root) }
                        Spacer(minLength: 0)
                    }
                    Text("settings.json and mcp.json can be edited by hand; changes apply while Rick is running.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                    Text("Rick · 0.2.0").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).padding(.top, 8)
                }.font(.rickBody)
            }.padding(.vertical, 12)
        }
        .onChange(of: core.customInstructions) { _, latest in draft.reconcile(latest) }
        .task {
            draft.reconcile(core.customInstructions)
            while !Task.isCancelled {
                core.refreshModelStatus()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation(); error = nil } catch { self.error = error.localizedDescription } }
    }
}

private struct PermissionsSettingsView: View {
    @State private var status = ComputerPermissions.current
    @State private var driverStatus: String?
    @State private var checkingDriver = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RickSectionHeader(title: "Permissions")
            row("Accessibility", granted: status.accessibility, detail: "Lets Rick read and operate other apps without moving your pointer.",
                request: ComputerPermissions.requestAccessibility, pane: ComputerPermissions.accessibilitySettings)
            row("Screen Recording", granted: status.screenRecording, detail: "Lets Rick look at an app's window when accessibility is not enough. macOS may ask you to restart Rick after you allow it.",
                request: ComputerPermissions.requestScreenRecording, pane: ComputerPermissions.screenRecordingSettings)
            if !status.accessibility || !status.screenRecording {
                Text(ComputerAppIdentity.current.permissionHelp).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).textSelection(.enabled)
                Button("Show this Rick in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
            }
            Button(checkingDriver ? "Checking background driver…" : "Check background driver") {
                checkingDriver = true
                Task { driverStatus = await ComputerDriverDiagnostics.check(); checkingDriver = false }
            }.disabled(checkingDriver)
            if let driverStatus { Text(driverStatus).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
            Text("Computer use is always available. Rick asks before the first action in each app and before anything that looks destructive, and never types into password fields. Stop or Control–Option–Escape ends a task.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
        .task {
            while !Task.isCancelled {
                status = .current
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func row(_ title: String, granted: Bool, detail: String, request: @escaping () -> Void, pane: URL) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? Color.rickSuccess : Color.rickWarning)
                .contentTransition(.symbolEffect(.replace))
                .rickAnimation(RickMotion.micro, value: granted)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.rickRow)
                Text(granted ? "Allowed" : "Not allowed").font(.rickCaption).foregroundStyle(granted ? Color.rickSuccess : Color.rickWarning)
                Text(detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            Spacer(minLength: 0)
            if !granted { Button("Allow…", action: request) }
            Button("Open Settings") { NSWorkspace.shared.open(pane) }
        }.padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Color.rickSurface))
    }
}

private struct ModelsSettingsView: View {
    @Bindable var core: RickCore
    @State private var error: String?
    @State private var pendingDelete: ModelSpec?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RickSectionHeader(title: "Models")
            if let notice = core.modelChoice.banner {
                Text(notice)
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextSecondary)
            }
            Picker("Chat model", selection: Binding(get: { ModelCatalog.requested(model: core.settingsFile.value.model).id },
                set: { id in perform { try await core.setModel(id) } })) {
                ForEach(ModelCatalog.all) { Text($0.displayName).tag($0.id) }
            }
            ForEach(ModelCatalog.all) { spec in row(spec) }
            if let message = error {
                Text(message).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled)
            }
            Text("Models download only when you press Download, into ~/.rick/models, and run on this Mac. A model that is missing or cannot load falls back to the Apple on-device model, so Rick keeps working offline. Loaded models are released after \(core.settingsFile.value.modelIdleMinutes) idle minutes or when memory runs low. Edit context_tokens and model_idle_minutes in settings.json.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
        .confirmationDialog("Delete this model?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            if let spec = pendingDelete { Button("Delete \(spec.displayName)", role: .destructive) { perform { try await core.deleteModel(spec) }; pendingDelete = nil } }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        }
    }

    private func row(_ spec: ModelSpec) -> some View {
        let status = core.status(of: spec)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(spec.displayName).font(.rickCaption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(label(status)).font(.rickFootnote).foregroundStyle(color(status))
                    .contentTransition(.numericText())
                    .rickAnimation(RickMotion.micro, value: label(status))
            }
            Text(details(spec)).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            if case .downloading(let fraction) = status { ProgressView(value: fraction) }
            if let failure = core.models.failures[spec.id] {
                Text(failure).font(.rickFootnote).foregroundStyle(Color.rickError).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if spec.isDownloadable {
                HStack {
                    switch status {
                    case .downloading: Button("Cancel") { core.models.cancel(spec) }
                    case .ready, .loaded: Button("Delete…", role: .destructive) { pendingDelete = spec }
                    default: Button(core.models.partialBytes(spec) > 0 ? "Resume download" : "Download") { core.models.download(spec) }
                            .disabled(core.models.isBusy)
                    }
                    Spacer(minLength: 0)
                }.font(.rickCaption)
            }
        }.padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.rickSurface))
    }

    private func label(_ status: RickCore.ModelStatus) -> String {
        switch status {
        case .builtIn: "Built in"
        case .notDownloaded: "Not downloaded"
        case .downloading(let fraction): "Downloading \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .ready: "Ready"
        case .loaded: "Loaded"
        }
    }

    private func color(_ status: RickCore.ModelStatus) -> Color {
        switch status {
        case .ready, .loaded, .builtIn: .rickSuccess
        case .downloading: .rickAccent
        case .notDownloaded: .rickTextTertiary
        }
    }

    private func details(_ spec: ModelSpec) -> String {
        guard spec.isDownloadable else { return "No download. Ships with macOS and needs Apple Intelligence." }
        let size = { (bytes: Int64) in bytes.formatted(.byteCount(style: .file)) }
        let context = ModelCatalog.contextTokens(for: spec, override: core.settingsFile.value.contextTokens) ?? 0
        let abilities = spec.capabilities.sorted { $0.rawValue < $1.rawValue }.map(\.title).joined(separator: ", ")
        return "About \(size(spec.diskBytes)) download, \(size(spec.memoryBytes)) of memory, \(context.formatted()) token context. \(abilities)."
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation(); error = nil } catch { self.error = error.localizedDescription } }
    }
}

private extension ModelCapability {
    var title: String {
        switch self {
        case .toolCalling: "Tools"
        case .guidedGeneration: "Structured output"
        case .reasoning: "Reasoning"
        case .vision: "Images"
        }
    }
}

private struct ExtensionsSettingsView: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    @State private var error: String?
    @State private var testing: Set<String> = []
    @State private var pendingRemoval: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                RickSectionHeader(title: "Skills", actionTitle: "Import…") { chooseSkill() }
                Text("Rick reads relevant workflows automatically. You can also type $skill-name to select one. Built-in skills can be disabled; imported skills can be removed.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                ForEach(core.skillCatalog) { skill in
                    HStack(alignment: .top, spacing: 8) {
                        Toggle(isOn: Binding(get: { core.enabledSkills.contains(where: { $0.name == skill.name }) },
                            set: { enabled in perform { try await core.setSkillEnabled(skill.name, enabled) } })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(skill.name).font(.rickCaption.weight(.semibold))
                                Text(skill.description).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                                ForEach(skill.mcp, id: \.server) { SkillMCPRow(dependency: $0, status: core.dependencyStatus[$0.server] ?? .configured) }
                            }
                        }
                        if skill.directory != nil {
                            Button { pendingRemoval = skill.name } label: { Image(systemName: "trash") }
                                .buttonStyle(.plain).help("Remove \(skill.name)")
                        }
                    }.padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.rickSurface))
                }
                HStack {
                    Button("Open skills folder") {
                        let url = core.skillLibrary.directory
                        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); NSWorkspace.shared.open(url) }
                        catch { self.error = error.localizedDescription }
                    }
                    Button("Refresh") { Task { await core.refreshSkills() } }
                }.font(.rickCaption)
                Text("Import a folder containing SKILL.md or select SKILL.md itself. Text references are supported; scripts are not run automatically.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            VStack(alignment: .leading, spacing: 10) {
                RickSectionHeader(title: "MCP connections", actionTitle: "Add…") { draft.showMCPImport.toggle() }
                Text("Connect external tools while keeping AI inference local. Local stdio servers run installed commands; remote servers receive tool arguments. Each tool call is reviewable before it is sent.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                if core.mcpServers.isEmpty { Text("No MCP servers added").font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                ForEach(core.mcpServers) { server in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Toggle(server.name, isOn: Binding(get: { server.enabled }, set: { value in perform { try await core.setMCPEnabled(server.name, value) } }))
                                .font(.rickCaption.weight(.semibold))
                            Button(testing.contains(server.name) ? "Testing…" : "Test") {
                                testing.insert(server.name)
                                Task { await core.testMCP(server.name); testing.remove(server.name) }
                            }.disabled(!server.enabled || testing.contains(server.name))
                            Button { perform { try await core.removeMCP(server.name) } } label: { Image(systemName: "trash") }
                                .buttonStyle(.plain).help("Remove connection")
                        }
                        Text("\(server.transport.rawValue) · MCP \(server.protocolVersion)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        if let status = core.mcpStatus[server.name] { Text(status).font(.rickFootnote).textSelection(.enabled) }
                    }.padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.rickSurface))
                }
                if draft.showMCPImport {
                    Text("Paste an mcpServers JSON configuration").font(.rickCaption)
                    TextEditor(text: $draft.mcpJSON).font(.system(size: 11, design: .monospaced)).frame(height: 135)
                        .scrollContentBackground(.hidden).padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.rickSurface))
                    HStack {
                        Button("Example") { draft.mcpJSON = "{\n  \"mcpServers\": {\n    \"my-server\": {\n      \"command\": \"/absolute/path/to/server\",\n      \"args\": [],\n      \"protocolVersion\": \"2025-11-25\"\n    }\n  }\n}" }
                        Button("Add servers") { perform { try await core.addMCPs(draft.mcpJSON); draft.mcpJSON = ""; draft.showMCPImport = false } }.disabled(draft.mcpJSON.isEmpty)
                    }
                    Text("Use command/args/env for stdio, or url/headers for Streamable HTTP. protocolVersion defaults to 2025-11-25; 2026-07-28 is also supported. Values are saved in ~/.rick/mcp.json, not encrypted. Use ${ENV_VAR} references for secrets available in Rick’s launch environment. OAuth sign-in, resources, prompts, and elicitation are not supported yet.")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            if let message = error ?? core.extensionError {
                HStack(alignment: .top) {
                    Text(message).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { error = nil; core.extensionError = nil }.font(.rickCaption)
                }
            }
        }
        .task { await core.refreshSkills() }
        .confirmationDialog("Remove this imported skill?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            if let name = pendingRemoval { Button("Remove \(name)", role: .destructive) { perform { try await core.removeSkill(name) }; pendingRemoval = nil } }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation(); error = nil } catch { self.error = error.localizedDescription } }
    }
    private func chooseSkill() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.message = "Choose a skill folder or its SKILL.md file."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do { try await core.importSkill(url); error = nil } catch { self.error = error.localizedDescription }
            }
        }
    }
}

private struct SkillMCPRow: View {
    let dependency: MCPDependency
    let status: MCPDependencyStatus

    private var label: String {
        switch status {
        case .configured: "configured"
        case .connected: "connected"
        case .missing: "missing from mcp.json"
        case .disabled: "disabled"
        case .error(let reason): "error: \(reason)"
        }
    }
    private var color: Color {
        switch status {
        case .connected: .rickSuccess
        case .configured: .rickTextTertiary
        case .disabled: .rickWarning
        case .missing, .error: .rickError
        }
    }

    var body: some View {
        let tools = dependency.tools.isEmpty ? "" : " (\(dependency.tools.joined(separator: ", ")))"
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "circle.fill").imageScale(.small).foregroundStyle(color).accessibilityHidden(true)
            Text("MCP \(dependency.server)\(tools): \(label)")
                .foregroundStyle(Color.rickTextTertiary).textSelection(.enabled)
        }.font(.rickFootnote).fixedSize(horizontal: false, vertical: true)
    }
}

func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}
