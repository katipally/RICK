import AppKit
import AVFoundation
import RChat
import RHome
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
    @State private var report = SettingsReport()
    @State private var direction: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            SettingsTabBar(selection: draft.tab, onSelect: select)
            SettingsBanner(report: report, standing: core.configError)
            ZStack {
                page.id(draft.tab).transition(.asymmetric(
                    insertion: .offset(x: reduceMotion ? 0 : direction * RickSpacing.xl).combined(with: .opacity)
                        .animation(RickMotion.animation(.reveal, reduceMotion: reduceMotion)),
                    removal: .opacity.animation(RickMotion.animation(.dismiss, reduceMotion: reduceMotion))))
            }
            // Below the notch's own animation reset, so the slide still runs.
            .rickAnimation(.dismiss, value: draft.tab)
        }
        .rickAnimation(.reveal, value: report.message)
        .environment(\.settingsReport, report)
        .onChange(of: core.customInstructions) { _, latest in draft.reconcile(latest) }
        .onAppear { draft.reconcile(core.customInstructions) }
    }

    private func select(_ tab: SettingsTab) {
        direction = tab.index > draft.tab.index ? 1 : -1
        draft.tab = tab
    }

    @ViewBuilder private var page: some View {
        switch draft.tab {
        case .general: SettingsPage { GeneralSettingsView(core: core, draft: draft) }
        case .models: SettingsPage { ModelsSettingsView(core: core) }
        case .voice: SettingsPage { VoiceSettingsView(core: core, showPrivacy: { select(.privacy) }) }
        case .privacy: SettingsPage { PrivacySettingsView(core: core) }
        case .extensions: SettingsPage { ExtensionsSettingsView(core: core, draft: draft) }
        }
    }
}

private struct GeneralSettingsView: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    @AppStorage(TurnDetail.key) private var showDetails = false
    @State private var driverStatus: String?
    @State private var checkingDriver = false
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection {
                SettingsToggle("Start Rick at login", isOn: Binding(get: { LoginItem.isRunning }, set: { value in
                    report.perform { let said = await LoginItem.perform(value ? .enable : .disable); if value, !LoginItem.isRunning { throw ChatError.unavailable(said) } }
                }))
                SettingsToggle("Open the notch when Rick answers",
                               footnote: "A closed notch opens by itself, without taking the keyboard, when an answer starts, a reply fails or an approval needs you. It closes again after the reply if you leave it alone.",
                               isOn: Binding(get: { core.autoOpenOnAnswer }, set: { value in report.attempt { try core.setAutoOpenOnAnswer(value) } }))
                SettingsRow("New conversation after", footnote: "Of inactivity. Earlier chats stay in History.") {
                    SettingsMenu(selection: Binding(get: { core.sessionGapMinutes }, set: { value in report.perform { try await core.setSessionGap(value) } }),
                                 options: [5, 15, 30, 60, 240], title: Self.duration)
                }
                SettingsToggle("Show details", footnote: "Shows steps, thinking and which model answered under each reply. Also in the right-click menu on a reply.", isOn: $showDetails)
            }
            SettingsSection("Custom instructions") { instructions }
            SettingsSection("File search") { FileSearchSettingsView(core: core) }
            SettingsDisclosure("Advanced") { advanced }
        }
    }

    @ViewBuilder private var instructions: some View {
        TextEditor(text: $draft.instructions).font(.rickBody).frame(height: RickSize.editor)
            .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
        if draft.instructionsChangedOnDisk {
            HStack {
                StatusLabel(text: "Changed on disk.", tone: .warning, symbol: "info.circle")
                Spacer()
                Button("Reload") { draft.sync(core.customInstructions) }
            }
        }
        SettingsRow("Applied to new messages.") {
            Button("Save instructions") { report.perform { try await core.setInstructions(draft.instructions) } }
                .disabled(draft.instructions == core.customInstructions)
        }
    }

    @ViewBuilder private var advanced: some View {
        SettingsSection("On-device model") {
            SettingsRow("Reply token budget", footnote: "The most the on-device model writes in one reply, capped to fit its context window. Long chats use recent turns; the full conversation remains in History.") {
                SettingsMenu(selection: Binding(get: { core.maxReplyTokens }, set: { value in report.perform { try await core.setReplyTokens(value) } }),
                             options: [128, 256, 512, 1024, 2048], title: { "\($0) tokens" })
            }
            SettingsRow("Unload on-device model after", footnote: "Rick keeps the last conversation warm while idle and lets it go sooner when memory runs low.") {
                SettingsMenu(selection: Binding(get: { core.settingsFile.value.modelIdleMinutes }, set: { value in report.perform { try await core.setModelIdleMinutes(value) } }),
                             options: [5, 10, 30, 60, 240], title: Self.duration)
            }
        }
        SettingsSection("Tools") {
            SettingsToggle("Allow scripts to answer approvals",
                           footnote: "Lets a program on this Mac allow Rick's approvals with rick approve, as the benchmark runner does. Risk: any program running as you could then allow a send, a delete or a shell command with no one watching. Keep it off unless you are running a benchmark.",
                           isOn: Binding(get: { core.settingsFile.value.scriptsMayAnswerApprovals }, set: { value in report.attempt { try core.setScriptsMayAnswerApprovals(value) } }))
            SettingsRow("Install command line tool", footnote: "The rick command talks to this app, so using it starts Rick if it is not running. Quitting Rick stops it; running tasks resume when Rick starts again.") {
                Button("Install") {
                    report.attempt {
                        let link = try CommandLineTool.install()
                        report.note("Linked \(link.path). Make sure \(link.deletingLastPathComponent().path) is on your PATH.")
                    }
                }
            }
            SettingsRow("Open ~/.rick in Finder", footnote: "settings.json and mcp.json can be edited by hand; changes apply while Rick is running.") {
                Button("Open") { NSWorkspace.shared.open(core.home.root) }
            }
        }
        SettingsSection("Computer use") {
            SettingsRow("Show this Rick in Finder", footnote: ComputerAppIdentity.current.permissionHelp) {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
            }
            SettingsRow("Check background driver", footnote: driverStatus, footnoteColor: .rickTextSecondary) {
                Button(checkingDriver ? "Checking…" : "Check") {
                    checkingDriver = true
                    Task { driverStatus = await ComputerDriverDiagnostics.check(); checkingDriver = false }
                }.disabled(checkingDriver)
            }
        }
        ConnectionsSettingsView(core: core)
        Text(Self.versionLine).settingsFootnote()
    }

    private static let versionLine = ["Rick", (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { "Version \($0)" }, "macOS 27+"]
        .compactMap { $0 }.joined(separator: " · ")

    private static func duration(_ minutes: Int) -> String {
        minutes % 60 == 0 ? "\(minutes / 60) hour\(minutes == 60 ? "" : "s")" : "\(minutes) minutes"
    }
}

private struct PrivacySettingsView: View {
    @Bindable var core: RickCore
    @State private var status = ComputerPermissions.current
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            approvals
            RememberedPermissionsView(core: core)
            SettingsSection("System access") {
                access("Accessibility", granted: status.accessibility, detail: "Lets Rick read and operate other apps without moving your pointer.",
                       request: ComputerPermissions.requestAccessibility, pane: ComputerPermissions.accessibilitySettings)
                access("Screen Recording", granted: status.screenRecording, detail: "Lets Rick look at an app's window when accessibility is not enough. macOS may ask you to restart Rick after you allow it.",
                       request: ComputerPermissions.requestScreenRecording, pane: ComputerPermissions.screenRecordingSettings)
                microphoneRow
            }
            SettingsSection("Browser") {
                SettingsToggle("Use a copy of my browser logins",
                               footnote: "Rick's browser starts from a copy of your last-used browser profile's cookies and logins, so pages you are already signed in to stay signed in. Your own browser is never touched. Turning this off deletes the copy.",
                               isOn: Binding(get: { core.settingsFile.value.browserUseRealProfile }, set: { value in report.perform { try await core.setBrowserUseRealProfile(value) } }))
                if core.settingsFile.value.browserUseRealProfile { BrowserConsentView(core: core) }
            }
            Text("Computer use is always available. Rick never types into password fields. In Ask once mode it asks before the first action in each app and before anything that looks destructive; in Auto mode it does not ask. Stop or Control–Option–Escape ends a task.")
                .settingsFootnote()
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                status = .current
                microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private var approvals: some View {
        let mode = core.settingsFile.value.approvalMode
        return SettingsSection("Approvals") {
            RickSegmented(options: [ApprovalMode.askOnce, .auto], selection: Binding(get: { mode }, set: { value in report.attempt { try core.setApprovalMode(value) } }),
                          title: { $0 == .askOnce ? "Ask once" : "Auto" })
            Text(mode == .askOnce
                 ? "Rick asks the first time. Choose Always allow on a card and it does not ask for that same action again. Routines that run while you are away still decline anything that needs an answer."
                 : "Rick never asks, even for shell commands, sends, deletes, computer use and routines that run while you are away. Only the hard blocks, such as sudo or erasing a disk, still stop it. Every action is still logged.")
                .settingsFootnote(mode == .auto ? .rickWarning : .rickTextTertiary)
        }
    }

    private func access(_ title: String, granted: Bool, detail: String, request: @escaping () -> Void, pane: URL) -> some View {
        SettingsRow(title, footnote: detail) {
            VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                StatusLabel(text: granted ? "Allowed" : "Not allowed", tone: granted ? .success : .warning)
                    .contentTransition(.symbolEffect(.replace)).rickAnimation(RickMotion.micro, value: granted)
                HStack(spacing: RickSpacing.xs) {
                    if !granted { Button("Allow…", action: request) }
                    Button("Open Settings") { NSWorkspace.shared.open(pane) }
                }
            }
        }
    }

    @ViewBuilder private var microphoneRow: some View {
        let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        switch microphone {
        case .authorized:
            SettingsRow("Microphone", footnote: "Lets Rick hear you when you talk. Dictation runs on this Mac.") { StatusLabel(text: "Allowed", tone: .success) }
        case .denied:
            SettingsRow("Microphone", footnote: "Lets Rick hear you when you talk. Dictation runs on this Mac.") {
                VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                    StatusLabel(text: "Not allowed", tone: .warning)
                    Button("Open Settings") { NSWorkspace.shared.open(pane) }
                }
            }
        case .restricted:
            SettingsRow("Microphone", footnote: "A policy on this Mac blocks microphone access for Rick.") { StatusLabel(text: "Restricted", tone: .warning) }
        default:
            SettingsRow("Microphone", footnote: "Rick asks for the microphone the first time you dictate.") { StatusLabel(text: "Not asked yet") }
        }
    }
}

private struct RememberedPermissionsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        let remembered = core.settingsFile.value.alwaysAllow.map(RememberedPermission.init)
        SettingsSection("Remembered permissions", actionTitle: remembered.isEmpty ? nil : "Reset all", action: { report.attempt { try core.forgetAllPermissions() } }) {
            if remembered.isEmpty {
                Text("Nothing yet. Always allow on an approval card adds it here, and Rick asks again once you remove it.").settingsFootnote()
            } else {
                ForEach(remembered) { entry in
                    HStack(alignment: .top, spacing: RickSpacing.md) {
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                            Text(entry.title.isEmpty ? entry.key : entry.title).font(.rickRow).lineLimit(2)
                            if let scope = entry.scope {
                                Text(scope).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3).truncationMode(.middle)
                            }
                            if entry.risk?.isHighStakes == true { Text("High risk").settingsFootnote(.rickWarning) }
                        }
                        Spacer(minLength: 0)
                        Button("Remove", role: .destructive) { report.attempt { try core.forgetPermission(entry.key) } }
                    }.help(entry.key)
                }
            }
        }
    }
}

private struct VoiceSettingsView: View {
    @Bindable var core: RickCore
    let showPrivacy: () -> Void
    @State private var accessibility = ComputerPermissions.current.accessibility
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var offeringNaturalVoice = false
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report

    private var missingPermission: String? {
        if core.voiceEnabled, !accessibility { return "Accessibility is off, so hold to talk works only while Rick is in front." }
        switch microphone {
        case .denied: return "Microphone access is off for Rick."
        case .restricted: return "Microphone access is restricted on this Mac."
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if let missingPermission {
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: missingPermission, tone: .warning)
                    Spacer(minLength: 0)
                    Button("Privacy", action: showPrivacy)
                }.font(.rickCaption)
            }
            SettingsSection("Talk") {
                SettingsToggle("Hold a key to talk",
                               footnote: "Hold \(core.voiceKey.label) alone for a moment, speak, then let go to send. Esc cancels, and pressing any other key during the hold abandons it. Dictation runs on this Mac.",
                               isOn: Binding(get: { core.voiceEnabled }, set: { save(enabled: $0, key: core.voiceKey) }))
                SettingsRow("Key") {
                    SettingsMenu(selection: Binding(get: { core.voiceKey }, set: { save(enabled: core.voiceEnabled, key: $0) }),
                                 options: PushToTalkKey.allCases, title: \.label)
                }.disabled(!core.voiceEnabled)
                Group {
                    SettingsToggle("Tap to talk",
                                   footnote: "Tap \(core.voiceKey.label) once to listen without holding it. Rick sends when you pause, and another tap sends early. Tapping while Rick speaks cuts it off. Esc cancels.",
                                   isOn: option(\.handsFreeEnabled))
                    SettingsToggle("Keep the conversation going", footnote: "After Rick speaks a reply, it listens once more and closes quietly when you say nothing.", isOn: option(\.conversationMode))
                }.disabled(!core.voiceEnabled)
            }
            SettingsSection("Speaking") {
                naturalVoice
                Group {
                    SettingsToggle("Say progress on long tasks", isOn: option(\.spokenProgress))
                    SettingsToggle("Say when background tasks finish", isOn: option(\.speakTaskResults))
                }.disabled(!core.voiceEnabled)
            }
            SettingsDisclosure("Advanced") {
                SettingsSection {
                    SettingsRow("Pause before sending", footnote: "How long you stay silent before Rick sends what you said.") {
                        RickStepper(value: option(\.endpointMs), range: 500...2000, step: 50, format: { "\($0) ms" })
                    }
                    SettingsRow("Listen for", footnote: "How long a follow-up may take to start.") {
                        RickStepper(value: option(\.conversationWindowSeconds), range: 3...15, format: { "\($0) s" })
                    }.disabled(!core.settingsFile.value.conversationMode)
                }.disabled(!core.voiceEnabled)
            }
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                accessibility = ComputerPermissions.current.accessibility
                microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    @ViewBuilder private var naturalVoice: some View {
        let model = core.voiceModel
        Group {
            SettingsToggle("Natural voice",
                           footnote: "Rick speaks with Phonon 31M, a voice that runs on this Mac. Without it, or if it fails, the system voice speaks.",
                           isOn: Binding(get: { core.naturalVoiceEnabled || offeringNaturalVoice }, set: setNaturalVoice))
            switch model.state {
            case .downloading(let fraction):
                HStack(spacing: RickSpacing.sm) {
                    ProgressView(value: fraction)
                    Button("Cancel") { model.cancel() }
                }
            case .installed:
                Button("Remove voice") { model.remove(); offeringNaturalVoice = false; save(naturalVoice: false) }
            case .missing, .failed:
                if offeringNaturalVoice {
                    Text("Download \(ByteCountFormatter.string(fromByteCount: NeuralVoiceModel.downloadBytes, countStyle: .file)) from huggingface.co to ~/.rick/models/phonon? Nothing downloads until you press Download.")
                        .settingsFootnote(.rickTextSecondary)
                    Button("Download") { model.download() }
                }
                if case .failed(let message) = model.state { StatusLabel(text: message, tone: .error) }
            }
        }
        .onChange(of: model.state) {
            guard model.state == .installed, offeringNaturalVoice else { return }
            offeringNaturalVoice = false
            save(naturalVoice: true)
        }
    }

    private func option<Value>(_ path: WritableKeyPath<RickSettings, Value>) -> Binding<Value> {
        Binding(get: { core.settingsFile.value[keyPath: path] }, set: { value in
            report.attempt { try core.setVoiceOption { $0[keyPath: path] = value } }
        })
    }

    private func setNaturalVoice(_ on: Bool) {
        if !on { core.voiceModel.cancel() }
        if on, !core.voiceModel.isInstalled { offeringNaturalVoice = true; return }
        offeringNaturalVoice = false
        save(naturalVoice: on)
    }

    private func save(naturalVoice: Bool) {
        report.attempt { try core.setNaturalVoice(naturalVoice) }
    }

    private func save(enabled: Bool, key: PushToTalkKey) {
        report.attempt { try core.setVoice(enabled: enabled, key: key) }
    }
}

/// The pure choices behind the Models pane.
enum ModelsPane {
    enum Source: CaseIterable {
        case thisMac, appleCloud, yourKey

        var title: String {
            switch self {
            case .thisMac: "This Mac"
            case .appleCloud: "Apple Cloud"
            case .yourKey: "Your key"
            }
        }

        /// The legacy `auto` (set from the command line) shows as This Mac and is kept until the person picks.
        init(_ route: RoutePreference) {
            switch route {
            case .local, .auto: self = .thisMac
            case .pcc: self = .appleCloud
            case .cloud: self = .yourKey
            }
        }
    }

    static let imageOutputs = ["off", "openai", "google", "openrouter", "apple"]

    static func title(_ provider: CloudProvider) -> String { provider == .google ? "Google Gemini" : provider.company }

    static func title(output: String) -> String {
        switch output {
        case "off": "Off"
        case "apple": "Apple Image Playground"
        default: CloudProvider(rawValue: output).map(title) ?? output
        }
    }

    static func title(inputRoute: String) -> String {
        switch inputRoute {
        case "same": "Same as chat"
        case "apple": "Apple Intelligence"
        default: CloudProvider(rawValue: inputRoute).map(title) ?? inputRoute
        }
    }

    static func title(_ effort: Effort) -> String { effort.rawValue.capitalized }

    static func route(_ source: Source, provider: CloudProvider) -> RoutePreference {
        switch source {
        case .thisMac: .local
        case .appleCloud: .pcc
        case .yourKey: .cloud(provider)
        }
    }

    /// The route a pick switches to now, or nil while it is not usable: Apple Cloud needs its consent, and a provider needs to be connected.
    static func usableRoute(_ source: Source, provider: CloudProvider, connected: Bool, privateCloud: Bool) -> RoutePreference? {
        let usable = switch source {
        case .thisMac: true
        case .appleCloud: privateCloud
        case .yourKey: connected
        }
        return usable ? route(source, provider: provider) : nil
    }

    /// Disconnecting the routed provider leaves nothing to answer, so chats fall back to This Mac.
    static func route(afterDisconnecting provider: CloudProvider, from route: RoutePreference) -> RoutePreference {
        route == .cloud(provider) ? .local : route
    }

    /// Turning Apple's consent on routes to it; turning it off while routed there falls back to This Mac.
    static func route(afterPrivateCloud allowed: Bool, from route: RoutePreference) -> RoutePreference {
        allowed ? .pcc : route == .pcc ? .local : route
    }

    /// The provider Your key shows: the last one picked here, else the routed one, else the first that is connected, else the first listed.
    static func keyProvider(route: RoutePreference, remembered: CloudProvider?, connected: [CloudProvider]) -> CloudProvider {
        if let remembered { return remembered }
        if case .cloud(let routed) = route { return routed }
        return connected.first ?? CloudProvider.allCases[0]
    }

    /// `same`, `apple`, then each connected provider whose model reads images; the stored choice stays on the list even when it no longer qualifies.
    static func imageInputChoices(configured: [CloudProvider], current: String) -> [String] {
        let all = ["same", "apple"] + configured.map(\.rawValue)
        return all.contains(current) ? all : all + [current]
    }

    /// A stored level the model no longer offers shows as Default.
    static func shown(_ stored: Effort, levels: [Effort]) -> Effort { levels.contains(stored) ? stored : .default }

    /// Why the chosen image output cannot draw yet, or nil. Apple's runs on this Mac.
    static func imageOutputNote(_ output: String, connected: Bool) -> String? {
        guard let provider = CloudProvider(rawValue: output), !connected else { return nil }
        return "Connect \(title(provider)) to draw with it."
    }

    /// The saved choice first, then the provider's list without a repeat. O(M).
    static func imageModelChoices(_ listed: [String], current: String) -> [String] {
        current.isEmpty || listed.contains(current) ? listed : [current] + listed
    }
}

private struct ModelsSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var remembered: CloudProvider?
    @State private var chosen: ModelsPane.Source?

    private var source: ModelsPane.Source { chosen ?? .init(core.routePreference) }
    private var provider: CloudProvider {
        ModelsPane.keyProvider(route: core.routePreference, remembered: remembered, connected: CloudProvider.allCases.filter { core.isConnected($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Where Rick thinks") {
                RickSegmented(options: ModelsPane.Source.allCases, selection: Binding(get: { source }, set: choose), title: \.title)
                switch source {
                case .thisMac: thisMac
                case .appleCloud: appleCloud
                case .yourKey: yourKey
                }
            }
            if source == .yourKey, core.isConnected(provider) { ModelChoiceView(core: core, provider: provider).id(provider) }
            if source != .thisMac {
                SettingsSection {
                    SettingsToggle("If unavailable, use This Mac", footnote: "Off ends at your choice: if it fails, Rick says so instead of answering on this Mac.",
                                   isOn: Binding(get: { core.fallbackToLocal }, set: { value in report.attempt { try core.setFallbackToLocal(value) } }))
                }
            }
            SettingsDisclosure("Images") { ImageSettingsView(core: core) }
        }
    }

    private func choose(_ next: ModelsPane.Source) {
        if case .cloud(let current) = core.routePreference { remembered = remembered ?? current }
        chosen = next
        route(next, provider: provider)
    }

    private func pick(_ next: CloudProvider) {
        remembered = next
        route(.yourKey, provider: next)
    }

    private func route(_ source: ModelsPane.Source, provider: CloudProvider) {
        guard let target = ModelsPane.usableRoute(source, provider: provider, connected: core.isConnected(provider), privateCloud: core.allowsPrivateCloud) else { return }
        report.attempt { try core.setRoute(target) }
    }

    private var thisMac: some View {
        let status = core.modelStatus
        let facts = [core.supportsImages ? "Reads images" : "Text only", core.contextSize.map { "\($0.formatted()) token window" }].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                Image(systemName: "apple.intelligence").font(.rickIcon).foregroundStyle(Color.rickAccent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(core.modelName).font(.rickRow)
                    StatusLabel(text: status.title, tone: status.isAvailable ? .success : .warning)
                    Text(status.isAvailable ? facts : status.detail).settingsFootnote()
                }
                Spacer(minLength: RickSpacing.sm)
                Button("Check again") { core.refreshModelStatus() }
            }
            if !status.isAvailable { Button("Open Apple Intelligence Settings") { openAppleIntelligenceSettings() } }
            if core.routePreference == .auto { Text("Automatic (set from the command line)").settingsFootnote(.rickTextSecondary) }
        }
    }

    private var appleCloud: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Apple's own servers answer when you pick this, and also step in when a request is too large for this Mac or your provider fails.")
                .settingsFootnote(.rickTextSecondary)
            SettingsToggle("Use Apple Private Cloud", footnote: ModelRouter.pccNote,
                           isOn: Binding(get: { core.allowsPrivateCloud }, set: { value in
                               report.attempt {
                                   try core.setPrivateCloud(allowed: value)
                                   try core.setRoute(ModelsPane.route(afterPrivateCloud: value, from: core.routePreference))
                               }
                           }))
        }
    }

    private var yourKey: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            SettingsRow("Provider") {
                SettingsMenu(selection: Binding(get: { provider }, set: pick), options: CloudProvider.allCases, title: { ModelsPane.title($0) })
            }
            KeySetupView(core: core, provider: provider).id(provider)
        }
    }
}

private struct KeySetupView: View {
    @Bindable var core: RickCore
    let provider: CloudProvider
    @Environment(\.settingsReport) private var report
    @State private var key = ""
    @State private var address: String?

    private var addressText: Binding<String> {
        Binding(get: { address ?? core.baseURL(for: provider) }, set: { address = $0 })
    }

    private var canConnect: Bool {
        provider == .custom ? provider.baseURL(entered: addressText.wrappedValue) != nil : !key.allSatisfy(\.isWhitespace)
    }

    var body: some View {
        if core.isConnected(provider) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.md) {
                StatusLabel(text: provider == .custom ? "Connected to \(provider.host(entered: core.baseURL(for: provider)))" : "Connected", tone: .success)
                Spacer(minLength: RickSpacing.sm)
                Button("Disconnect", role: .destructive) {
                    report.attempt {
                        try core.setRoute(ModelsPane.route(afterDisconnecting: provider, from: core.routePreference))
                        try core.disconnect(provider)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if provider == .custom { addressField }
                HStack(spacing: RickSpacing.sm) {
                    SecureField(provider.keyRequired ? "API key" : "API key (optional)", text: $key).rickField().onSubmit(connect)
                    Button("Connect", action: connect).disabled(!canConnect)
                }
                Text("Connecting sends your messages, and anything Rick reads for a task, to \(provider == .custom ? provider.host(entered: addressText.wrappedValue) : provider.company).\(provider.keyRequired ? " Your key stays in your Keychain." : "")")
                    .settingsFootnote()
            }
        }
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            TextField("Server address", text: addressText, prompt: Text("http://localhost:11434/v1")).rickField().autocorrectionDisabled().onSubmit(connect)
            HStack(spacing: RickSpacing.sm) {
                Button("Ollama") { address = "http://localhost:11434/v1" }
                Button("LM Studio") { address = "http://localhost:1234/v1" }
            }.font(.rickCaption)
            if let problem = provider.addressProblem(entered: addressText.wrappedValue) { StatusLabel(text: problem, tone: .error) }
        }
    }

    private func connect() {
        guard canConnect else { return }
        report.attempt {
            if provider == .custom { try core.setBaseURL(addressText.wrappedValue, for: provider) }
            try core.connect(provider, key: key)
            try core.setRoute(.cloud(provider))
            key = ""
            address = nil
        }
    }
}

enum CloudModelPicker {
    /// Models whose id or friendly name contains `query`, ignoring case. O(M).
    static func matching(_ models: [ListedModel], _ query: String) -> [ListedModel] {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return models }
        return models.filter { $0.id.localizedCaseInsensitiveContains(wanted) || $0.name.title.localizedCaseInsensitiveContains(wanted) }
    }

    /// The provider's recommended models first, then the rest, both narrowed by `query`. The current choice is always listed, even when the provider's list is not. O(M).
    static func sections(_ provider: CloudProvider, listed: [ListedModel], current: String, matching query: String) -> (recommended: [ListedModel], others: [ListedModel]) {
        let all = current.isEmpty || listed.contains { $0.id == current } ? listed : [ListedModel(id: current)] + listed
        let split = provider.sections(of: all)
        return (matching(split.recommended, query), matching(split.others, query))
    }

    /// What Return in the search field commits: the model whose id is exactly what was typed, else the only one left after filtering. O(M).
    static func submitted(_ models: [ListedModel], typed query: String) -> ListedModel? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = models.first(where: { $0.id == wanted }) { return exact }
        let matches = matching(models, wanted)
        return matches.count == 1 ? matches.first : nil
    }
}

private struct ModelChoiceView: View {
    @Bindable var core: RickCore
    let provider: CloudProvider
    @Environment(\.settingsReport) private var report
    @State private var listing: [ListedModel] = []
    @State private var listingIdentity: String?
    @State private var loading = false
    @State private var loadTicket: UUID?
    @State private var search = ""
    @State private var viewport: CGFloat?

    private var identity: String { "\(core.isConnected(provider)) \(core.baseURL(for: provider))" }

    var body: some View {
        let current = core.cloudModel(for: provider)
        let found = CloudModelPicker.sections(provider, listed: listing, current: current, matching: search)
        let typed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let levels = Effort.levels(provider: provider.rawValue, modelID: current)
        SettingsSection("Model", actionTitle: loading ? "Loading…" : "Refresh") { if !loading { Task { await load(refresh: true) } } }
        content: {
            TextField("Search, or type a model id", text: $search).rickField().autocorrectionDisabled()
                .onSubmit { if let model = CloudModelPicker.submitted(found.recommended + found.others, typed: search) { choose(model.id) } }
            if !typed.isEmpty, !(found.recommended + found.others).contains(where: { $0.id == typed }) {
                Button { choose(typed) } label: { Text("Use “\(typed)”").lineLimit(1).truncationMode(.middle) }.font(.rickCaption)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    if found.recommended.isEmpty && found.others.isEmpty && typed.isEmpty {
                        Text(loading ? "Loading models…" : provider == .custom ? "No models listed. Check the address, or type the model id." : "No models listed. Type the model id.").settingsFootnote()
                    }
                    group(found.recommended, title: "Recommended", current: current)
                    group(found.others, title: found.recommended.isEmpty ? nil : "All models", current: current)
                }
            }
            .frame(maxHeight: viewport.map { $0 * RickSize.listShare }).scrollBounceBehavior(.basedOnSize)
            .background {
                Color.clear.containerRelativeFrame(.vertical)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            }
            if !levels.isEmpty {
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text("Thinking")
                    RickSegmented(options: levels, selection: Binding(get: { ModelsPane.shown(core.reasoningEffort(for: provider.rawValue), levels: levels) },
                                                                      set: { value in report.attempt { try core.setReasoningEffort(value, for: provider.rawValue) } }),
                                  title: { ModelsPane.title($0) })
                }
            }
        }
        .task(id: identity) { await load() }
    }

    @ViewBuilder private func group(_ models: [ListedModel], title: String?, current: String) -> some View {
        if !models.isEmpty {
            if let title { Text(title).font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).padding(.top, RickSpacing.xs) }
            ForEach(models) { model in ModelRow(model: model, selected: model.id == current) { choose(model.id) } }
        }
    }

    /// A listing belongs to the address and consent it was fetched under. Only the newest fetch may store its result.
    private func load(refresh: Bool = false) async {
        let now = identity, ticket = UUID()
        loadTicket = ticket
        if listingIdentity != now { listing = [] }
        loading = true
        defer { if loadTicket == ticket { loading = false } }
        let found = await core.listedModels(provider, refresh: refresh)
        guard !Task.isCancelled, loadTicket == ticket, identity == now else { return }
        listing = found
        listingIdentity = now
    }

    private func choose(_ id: String) {
        report.attempt { try core.setCloudModel(id.trimmingCharacters(in: .whitespacesAndNewlines), for: provider) }
        search = ""
    }
}

private struct ModelRow: View {
    let model: ListedModel
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let name = model.name
        Button(action: action) {
            HStack(spacing: RickSpacing.sm) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(name.title).font(.rickRow).foregroundStyle(Color.rickTextPrimary).lineLimit(1).truncationMode(.middle)
                    if let vendor = name.vendor { Text(vendor).lineLimit(1).settingsFootnote() }
                }
                Spacer(minLength: RickSpacing.sm)
                if model.acceptsImages == true { Image(systemName: "photo").accessibilityLabel("Reads images") }
                if let tokens = model.contextTokens { Text(tokens.formatted(.number.notation(.compactName))) }
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.rickAccent) }
            }
            .font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            .padding(.vertical, RickSpacing.xs).padding(.horizontal, RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control).fill(selected ? Color.rickSurfaceActive : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(model.id).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ImageSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var listed: [String] = []
    @State private var loading = false

    private var output: String { core.imageOutput }
    private var connected: Bool { CloudProvider(rawValue: output).map { core.isConnected($0) } ?? true }

    var body: some View {
        let capable = CloudProvider.allCases.filter { core.isConnected($0) && core.seesImages($0) }
        SettingsSection {
            SettingsRow("Image input", footnote: "If the chat model can't see images, Apple Intelligence reads them.") {
                SettingsMenu(selection: Binding(get: { core.imageRoute }, set: { value in report.attempt { try core.setImageRoute(value) } }),
                             options: ModelsPane.imageInputChoices(configured: capable, current: core.imageRoute), title: { ModelsPane.title(inputRoute: $0) })
            }
            SettingsRow("Image output") {
                SettingsMenu(selection: Binding(get: { output }, set: { value in report.attempt { try core.setImageOutput(value) } }),
                             options: ModelsPane.imageOutputs, title: { ModelsPane.title(output: $0) })
            }
            if output != "off" {
                SettingsRow("Image model") {
                    HStack(spacing: RickSpacing.sm) {
                        if loading { ProgressView().controlSize(.small) }
                        SettingsMenu(selection: Binding(get: { core.imageOutputModel(for: output) }, set: { value in report.attempt { try core.setImageOutputModel(value, for: output) } }),
                                     options: [""] + ModelsPane.imageModelChoices(listed, current: core.imageOutputModel(for: output)),
                                     title: { $0.isEmpty ? "Default" : ModelName($0).title })
                    }
                }
                if let note = ModelsPane.imageOutputNote(output, connected: connected) { StatusLabel(text: note, tone: .warning) }
            }
        }
        .task(id: "\(output) \(connected)") {
            listed = []
            guard output != "off" else { return }
            loading = true
            defer { loading = false }
            let found = await core.imageModels(for: output)
            if !Task.isCancelled { listed = found }
        }
    }
}

private struct ExtensionsSettingsView: View {
    @Bindable var core: RickCore
    @Bindable var draft: SettingsDraft
    @Environment(\.settingsReport) private var report
    @State private var testing: Set<String> = []
    @State private var pendingRemoval: String?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Skills", actionTitle: "Import…", action: chooseSkill) {
                Text("Rick reads relevant workflows automatically. You can also type $skill-name to select one. Built-in skills can be disabled; imported skills can be removed.")
                    .settingsFootnote(.rickTextSecondary)
                ForEach(core.skillCatalog) { skill in
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        HStack(alignment: .top, spacing: RickSpacing.sm) {
                            SettingsToggle(skill.name, footnote: skill.description, footnoteColor: .rickTextSecondary,
                                           isOn: Binding(get: { core.enabledSkills.contains(where: { $0.name == skill.name }) },
                                                         set: { enabled in report.perform { try await core.setSkillEnabled(skill.name, enabled) } }))
                            if skill.directory != nil {
                                Button { pendingRemoval = skill.name } label: { Image(systemName: "trash") }
                                    .buttonStyle(.rick(.ghost, size: .bare)).help("Remove \(skill.name)")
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
            }
            SettingsSection("MCP connections", actionTitle: "Add…") { draft.showMCPImport.toggle() } content: {
                Text("Connect external tools while keeping AI inference local. Local stdio servers run installed commands; remote servers receive tool arguments. Each tool call is reviewable before it is sent.")
                    .settingsFootnote(.rickTextSecondary)
                if core.mcpServers.isEmpty { Text("No MCP servers added").settingsFootnote() }
                ForEach(core.mcpServers) { server in
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        HStack(spacing: RickSpacing.sm) {
                            SettingsToggle(server.name, footnote: "\(server.transport.rawValue) · MCP \(server.protocolVersion)",
                                           isOn: Binding(get: { server.enabled }, set: { value in report.perform { try await core.setMCPEnabled(server.name, value) } }))
                            Button(testing.contains(server.name) ? "Testing…" : "Test") {
                                testing.insert(server.name)
                                Task { await core.testMCP(server.name); testing.remove(server.name) }
                            }.disabled(!server.enabled || testing.contains(server.name))
                            Button { report.perform { try await core.removeMCP(server.name) } } label: { Image(systemName: "trash") }
                                .buttonStyle(.rick(.ghost, size: .bare)).help("Remove connection")
                        }
                        if let status = core.mcpStatus[server.name] { StatusLabel(text: status, tone: Self.tone(of: status)) }
                    }
                }
                if draft.showMCPImport {
                    Text("Paste an mcpServers JSON configuration").settingsFootnote(.rickTextSecondary)
                    TextEditor(text: $draft.mcpJSON).font(.rickMono).frame(height: RickSize.editorTall)
                        .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
                    HStack {
                        Button("Example") { draft.mcpJSON = "{\n  \"mcpServers\": {\n    \"my-server\": {\n      \"command\": \"/absolute/path/to/server\",\n      \"args\": [],\n      \"protocolVersion\": \"2025-11-25\"\n    }\n  }\n}" }
                        Button("Add servers") { report.perform { try await core.addMCPs(draft.mcpJSON); draft.mcpJSON = ""; draft.showMCPImport = false } }.disabled(draft.mcpJSON.isEmpty)
                    }.font(.rickCaption)
                    Text("Use command/args/env for stdio, or url/headers for Streamable HTTP. protocolVersion defaults to 2025-11-25; 2026-07-28 is also supported. Values are saved in ~/.rick/mcp.json, not encrypted. Use ${ENV_VAR} references for secrets available in Rick’s launch environment. OAuth sign-in, resources, prompts, and elicitation are not supported yet.")
                        .settingsFootnote()
                }
            }
            RoutinesSettingsView(core: core)
        }
        .onChange(of: core.extensionError, initial: true) { if let message = core.extensionError { report.fail(message); core.extensionError = nil } }
        .task { await core.refreshSkills() }
        .confirmationDialog("Remove this imported skill?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            if let name = pendingRemoval { Button("Remove \(name)", role: .destructive) { report.perform { try await core.removeSkill(name) }; pendingRemoval = nil } }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }
    }
    private static func tone(of status: String) -> SettingsTone {
        status.hasPrefix("Connected") ? .success : status.hasPrefix("Connecting") ? .neutral : .error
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
        case .configured: "configured"
        case .connected: "connected"
        case .missing: "missing from mcp.json"
        case .disabled: "disabled"
        case .error(let reason): "error: \(reason)"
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

func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}
