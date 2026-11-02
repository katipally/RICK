import AppKit
import AVFoundation
import RChat
import RModels
import SwiftUI

/// Unsaved edits and the open subtab, held by whoever shows Settings so a tab switch does not discard them.
@MainActor @Observable
final class SettingsDraft {
    var instructions = ""
    /// What the editor last matched on disk; any difference is an unsaved edit.
    var syncedInstructions = ""
    var instructionsChangedOnDisk = false
    var mcpJSON = ""
    var showMCPImport = false
    var tab = SettingsTab.general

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
    @State private var direction: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            SettingsTabBar(selection: draft.tab, flagged: core.models.failures.isEmpty ? [] : [.models], onSelect: select)
            if let message = error ?? core.configError { Text(message).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
            ZStack {
                page.id(draft.tab).transition(.asymmetric(
                    insertion: .offset(x: reduceMotion ? 0 : direction * RickSpacing.xl).combined(with: .opacity)
                        .animation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)),
                    removal: .opacity.animation(RickMotion.animation(.dismiss, reduceMotion: reduceMotion))))
            }
            // Below the notch's own animation reset, so the slide still runs.
            .rickAnimation(.dismiss, value: draft.tab)
        }
        .toggleStyle(RickToggleStyle())
        .onChange(of: core.customInstructions) { _, latest in draft.reconcile(latest) }
        .onAppear { draft.reconcile(core.customInstructions) }
    }

    private func select(_ tab: SettingsTab) {
        direction = tab.index > draft.tab.index ? 1 : -1
        draft.tab = tab
    }

    @ViewBuilder private var page: some View {
        switch draft.tab {
        case .general: scrolling { general }
        case .models: scrolling { ModelsSettingsView(core: core) }
        case .voice: scrolling { VoiceSettingsView(core: core) }
        case .permissions: scrolling { PermissionsSettingsView() }
        case .connections: scrolling { ConnectionsSettingsView(core: core) }
        case .memory: scrolling { MemorySettingsView(core: core) }
        case .extensions: scrolling { ExtensionsSettingsView(core: core, draft: draft) }
        case .agentTasks:
            scrolling {
                AgentTasksView(journal: core.taskJournal, canResume: chat?.canResumeTask == true) { record in
                    chat?.resumeTask(record)
                    onTaskResume()
                }
            }
        case .about: scrolling { about }
        }
    }

    private func scrolling<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            content().font(.rickBody).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, RickSpacing.xs)
        }.scrollBounceBehavior(.basedOnSize)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Toggle("Open the notch when Rick answers", isOn: Binding(get: { core.autoOpenOnAnswer }, set: { value in
                perform { try core.setAutoOpenOnAnswer(value) }
            }))
            Text("A closed notch opens by itself, without taking the keyboard, when an answer starts, a reply fails or an approval needs you. It closes again after the reply if you leave it alone.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            Toggle("Allow scripts to answer approvals", isOn: Binding(get: { core.settingsFile.value.scriptsMayAnswerApprovals }, set: { value in
                perform { try core.setScriptsMayAnswerApprovals(value) }
            }))
            Text("Lets a program on this Mac allow Rick's approvals with rick approve, as the benchmark runner does. Risk: any program running as you could then allow a send, a delete or a shell command with no one watching. Keep it off unless you are running a benchmark.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            Toggle("Use a copy of my browser logins", isOn: Binding(get: { core.settingsFile.value.browserUseRealProfile }, set: { value in
                perform { try await core.setBrowserUseRealProfile(value) }
            }))
            Text("Rick's browser starts from a copy of your last-used browser profile's cookies and logins, so pages you are already signed in to stay signed in. Your own browser is never touched. Turning this off deletes the copy.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            if core.settingsFile.value.browserUseRealProfile { BrowserConsentView(core: core) }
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
            TextEditor(text: $draft.instructions).font(.rickBody).frame(height: RickSize.editor)
                .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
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
            Toggle("Start Rick at login", isOn: Binding(get: { LoginItem.isRunning }, set: { value in
                perform { let said = await LoginItem.perform(value ? .enable : .disable); if value, !LoginItem.isRunning { throw ChatError.unavailable(said) } }
            }))
            HStack {
                Button("Install command line tool") { perform { let link = try CommandLineTool.install(); throw ChatError.unavailable("Linked \(link.path). Make sure \(link.deletingLastPathComponent().path) is on your PATH.") } }
                Spacer(minLength: 0)
            }
            Text("The rick command talks to this app, so using it starts Rick if it is not running. Quitting Rick stops it; running tasks resume when Rick starts again.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private var about: some View {
        VStack(spacing: RickSpacing.xs) {
            Text("Rick").font(.rickGreeting)
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text("Version \(version)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
            Text("macOS 27+").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }.frame(maxWidth: .infinity).padding(.vertical, RickSpacing.xl)
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation(); error = nil } catch { self.error = error.localizedDescription } }
    }
}

private struct PermissionsSettingsView: View {
    @State private var status = ComputerPermissions.current
    @State private var driverStatus: String?
    @State private var checkingDriver = false
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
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
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                status = .current
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func row(_ title: String, granted: Bool, detail: String, request: @escaping () -> Void, pane: URL) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? Color.rickSuccess : Color.rickWarning)
                .contentTransition(.symbolEffect(.replace))
                .rickAnimation(RickMotion.micro, value: granted)
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(title).font(.rickRow)
                Text(granted ? "Allowed" : "Not allowed").font(.rickCaption).foregroundStyle(granted ? Color.rickSuccess : Color.rickWarning)
                Text(detail).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            Spacer(minLength: 0)
            if !granted { Button("Allow…", action: request) }
            Button("Open Settings") { NSWorkspace.shared.open(pane) }
        }.rickCard()
    }
}

private struct VoiceSettingsView: View {
    @Bindable var core: RickCore
    @State private var accessibility = ComputerPermissions.current.accessibility
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var error: String?
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Toggle("Hold a key to talk", isOn: Binding(get: { core.voiceEnabled }, set: { save(enabled: $0, key: core.voiceKey) }))
            Picker("Key", selection: Binding(get: { core.voiceKey }, set: { save(enabled: core.voiceEnabled, key: $0) })) {
                ForEach(PushToTalkKey.allCases) { Text($0.label).tag($0) }
            }.disabled(!core.voiceEnabled)
            Text("Hold \(core.voiceKey.label) alone for a moment, speak, then let go to send. Esc cancels, and pressing any other key during the hold abandons it. Dictation runs on this Mac.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            if core.voiceEnabled, !accessibility {
                notice("Accessibility is off, so hold to talk works only while Rick is in front.", allow: ComputerPermissions.requestAccessibility, pane: ComputerPermissions.accessibilitySettings)
            }
            switch microphone {
            case .denied: notice("Microphone access is off for Rick.", allow: nil, pane: Self.microphoneSettings)
            case .restricted: notice("Microphone access is restricted on this Mac.", allow: nil, pane: nil)
            case .notDetermined: Text("Rick asks for the microphone the first time you dictate.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            default: EmptyView()
            }
            if let error { Text(error).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                accessibility = ComputerPermissions.current.accessibility
                microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private static let microphoneSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!

    private func save(enabled: Bool, key: PushToTalkKey) {
        do { try core.setVoice(enabled: enabled, key: key); error = nil } catch { self.error = error.localizedDescription }
    }

    private func notice(_ text: String, allow: (() -> Void)?, pane: URL?) -> some View {
        HStack(spacing: RickSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.rickWarning)
            Text(text).font(.rickCaption).foregroundStyle(Color.rickWarning)
            Spacer(minLength: 0)
            if let allow { Button("Allow…", action: allow) }
            if let pane { Button("Open Settings") { NSWorkspace.shared.open(pane) } }
        }.rickCard()
    }
}

private struct ModelsSettingsView: View {
    @Bindable var core: RickCore
    @State private var error: String?
    @State private var pendingDelete: ModelSpec?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "Apple Intelligence", actionTitle: "Check again") { core.refreshModelStatus() }
            HStack(alignment: .top, spacing: RickSpacing.md) {
                Image(systemName: "apple.intelligence").font(.rickIcon).foregroundStyle(Color.rickAccent)
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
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
            }.rickCard()
            if !core.modelStatus.isAvailable {
                Button("Open Apple Intelligence Settings") { openAppleIntelligenceSettings() }
            }
            Text("By default AI inference runs on this Mac and nothing is sent anywhere. Cloud models below are off until you pick one, add your own key and agree.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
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
            CloudSettingsView(core: core)
        }
        .confirmationDialog("Delete this model?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            if let spec = pendingDelete { Button("Delete \(spec.displayName)", role: .destructive) { perform { try await core.deleteModel(spec) }; pendingDelete = nil } }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        }
    }

    private func row(_ spec: ModelSpec) -> some View {
        let status = core.status(of: spec)
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Text(spec.displayName).font(.rickCaption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: RickSpacing.sm)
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
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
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

private struct CloudSettingsView: View {
    @Bindable var core: RickCore
    @State private var error: String?
    @State private var keys: [CloudProvider: String] = [:]
    @State private var asking: CloudProvider?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSectionHeader(title: "Cloud models")
            Picker("Replies come from", selection: Binding(get: { core.routePreference.setting }, set: { value in perform { try core.setRoute(RoutePreference(setting: value)) } })) {
                Text("This Mac only").tag("local")
                Text("Automatic").tag("auto")
                Text("Apple Private Cloud Compute").tag("pcc")
                ForEach(CloudProvider.allCases) { Text($0.company).tag($0.rawValue) }
            }
            Text("Automatic answers on this Mac and uses a cloud model only when a request is too large for it or has images it cannot read. A chosen provider falls back to Apple’s cloud if you allow it below, then this Mac, and Rick says so when it does.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Apple Private Cloud Compute").font(.rickCaption.weight(.semibold))
                Text(ModelRouter.pccNote).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Let Rick use Private Cloud", isOn: Binding(get: { core.allowsPrivateCloud }, set: { value in perform { try core.setPrivateCloud(allowed: value) } })).font(.rickCaption)
                Text("Off by default. When on, a request that is too large for this Mac, or a chosen provider that fails, can go to Apple’s Private Cloud Compute, which runs on Apple’s own servers. Nothing goes there while this is off, unless you pick it above.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
            ForEach(CloudProvider.allCases) { provider in card(provider) }
            if let message = error { Text(message).font(.rickCaption).foregroundStyle(Color.rickError).textSelection(.enabled) }
        }
        .confirmationDialog("Send data to \(asking?.company ?? "this provider")?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { provider in
            Button("Agree and allow") { perform { try core.setConsent(provider, granted: true) }; asking = nil }
            Button("Cancel", role: .cancel) { asking = nil }
        } message: { Text($0.disclosure) }
    }

    private func card(_ provider: CloudProvider) -> some View {
        let keyed = core.keyedProviders.contains(provider), allowed = core.hasConsent(provider)
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Text(provider.company).font(.rickCaption.weight(.semibold))
                Spacer(minLength: RickSpacing.sm)
                Text(keyed && allowed ? "Ready" : keyed ? "Needs your OK" : "No key").font(.rickFootnote)
                    .foregroundStyle(keyed && allowed ? Color.rickSuccess : Color.rickTextTertiary)
            }
            HStack(spacing: RickSpacing.sm) {
                SecureField(keyed ? "Replace key" : "API key", text: Binding(get: { keys[provider, default: ""] }, set: { keys[provider] = $0 }))
                Button("Save") { perform { try core.saveKey(keys[provider, default: ""], for: provider); keys[provider] = nil } }
                    .disabled(keys[provider, default: ""].trimmingCharacters(in: .whitespaces).isEmpty)
                if keyed { Button("Remove", role: .destructive) { perform { try core.removeKey(for: provider) } } }
            }.font(.rickCaption)
            Picker("Model", selection: Binding(get: { core.cloudModel(for: provider) }, set: { id in perform { try core.setCloudModel(id, for: provider) } })) {
                ForEach(provider.models, id: \.self) { Text($0).tag($0) }
            }.font(.rickCaption)
            HStack {
                Text(allowed ? "You allowed Rick to send data to \(provider.company)." : "Nothing is sent to \(provider.company) until you agree.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: RickSpacing.sm)
                if allowed { Button("Withdraw") { perform { try core.setConsent(provider, granted: false) } } }
                else { Button("Review…") { asking = provider } }
            }.font(.rickCaption)
            Text("The key stays in your Keychain, is sent only to \(provider.host), and never appears in logs, history or task files.")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
        }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }

    private func perform(_ operation: @escaping @MainActor () throws -> Void) {
        do { try operation(); error = nil } catch { self.error = error.localizedDescription }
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
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Skills", actionTitle: "Import…") { chooseSkill() }
                Text("Rick reads relevant workflows automatically. You can also type $skill-name to select one. Built-in skills can be disabled; imported skills can be removed.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                ForEach(core.skillCatalog) { skill in
                    HStack(alignment: .top, spacing: RickSpacing.sm) {
                        Toggle(isOn: Binding(get: { core.enabledSkills.contains(where: { $0.name == skill.name }) },
                            set: { enabled in perform { try await core.setSkillEnabled(skill.name, enabled) } })) {
                            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                                Text(skill.name).font(.rickCaption.weight(.semibold))
                                Text(skill.description).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                                ForEach(skill.mcp, id: \.server) { SkillMCPRow(dependency: $0, status: core.dependencyStatus[$0.server] ?? .configured) }
                            }
                        }
                        if skill.directory != nil {
                            Button { pendingRemoval = skill.name } label: { Image(systemName: "trash") }
                                .buttonStyle(RickPressStyle()).help("Remove \(skill.name)")
                        }
                    }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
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
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "MCP connections", actionTitle: "Add…") { draft.showMCPImport.toggle() }
                Text("Connect external tools while keeping AI inference local. Local stdio servers run installed commands; remote servers receive tool arguments. Each tool call is reviewable before it is sent.")
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                if core.mcpServers.isEmpty { Text("No MCP servers added").font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                ForEach(core.mcpServers) { server in
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        HStack {
                            Toggle(server.name, isOn: Binding(get: { server.enabled }, set: { value in perform { try await core.setMCPEnabled(server.name, value) } }))
                                .font(.rickCaption.weight(.semibold))
                            Button(testing.contains(server.name) ? "Testing…" : "Test") {
                                testing.insert(server.name)
                                Task { await core.testMCP(server.name); testing.remove(server.name) }
                            }.disabled(!server.enabled || testing.contains(server.name))
                            Button { perform { try await core.removeMCP(server.name) } } label: { Image(systemName: "trash") }
                                .buttonStyle(RickPressStyle()).help("Remove connection")
                        }
                        Text("\(server.transport.rawValue) · MCP \(server.protocolVersion)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        if let status = core.mcpStatus[server.name] { Text(status).font(.rickFootnote).textSelection(.enabled) }
                    }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
                }
                if draft.showMCPImport {
                    Text("Paste an mcpServers JSON configuration").font(.rickCaption)
                    TextEditor(text: $draft.mcpJSON).font(.rickMono).frame(height: RickSize.editorTall)
                        .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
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
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xs) {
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
