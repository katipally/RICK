import AppKit
import AVFoundation
import RChat
import RComputer
import RHome
import RMCP
import RModels
import RTools
import SwiftUI
import UniformTypeIdentifiers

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
    @Environment(\.settingsReport) private var report
    private let updater = Updater.shared

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection {
                SettingsToggle("Open the notch when Rick answers",
                               footnote: "A closed notch opens by itself, without taking the keyboard, once Rick has finished an answer. While Rick works, only the pill under the notch shows it. It closes again if you leave it alone.",
                               isOn: Binding(get: { core.autoOpenOnAnswer }, set: { value in report.attempt { try core.setAutoOpenOnAnswer(value) } }))
                SettingsToggle("Notify me about background tasks",
                               footnote: "A banner when a task finishes, fails, stops at its limit or needs you, while the notch is closed. An approval banner can allow a low-risk action once; anything risky only opens Rick. Turn Rick on in System Settings > Notifications if macOS blocks it.",
                               isOn: Binding(get: { core.notifyTaskUpdates }, set: { value in report.attempt { try core.setNotifyTaskUpdates(value) } }))
                SettingsToggle("Suggest things to remember",
                               footnote: "After a reply, Rick may offer to remember a lasting fact you stated about yourself, such as a pet's name. It reads only your own words, on this Mac, and saves nothing until you say Yes.",
                               isOn: Binding(get: { core.memorySuggestions }, set: { value in report.attempt { try core.setMemorySuggestions(value) } }))
                SettingsToggle("Show chats and memories in Spotlight",
                               footnote: "Adds chat titles with a short preview, and saved memories, to Spotlight on this Mac, so they show up in system search. Anyone who can use this Mac's search can read them. Turning it off removes them.",
                               isOn: Binding(get: { core.spotlightIndex }, set: { value in report.attempt { try core.setSpotlightIndex(value) } }))
                SettingsRow("New conversation after", footnote: "Of inactivity. Earlier chats stay in History.") {
                    SettingsMenu(selection: Binding(get: { core.sessionGapMinutes }, set: { value in report.perform { try await core.setSessionGap(value) } }),
                                 options: [5, 15, 30, 60, 240], title: Self.duration)
                }
                SettingsToggle("Show details", footnote: "Shows steps, thinking and which model answered under each reply. Also in the right-click menu on a reply.", isOn: $showDetails)
            }
            SettingsSection("Custom instructions") { instructions }
            SettingsSection("File search") { FileSearchSettingsView(core: core) }
            SettingsSection("Proactive") { ProactiveSettingsView(core: core) }
            if updater.isEnabled {
                SettingsSection("Updates") {
                    SettingsToggle("Check for updates automatically", isOn: Binding(get: { updater.automaticChecks }, set: { updater.automaticChecks = $0 }))
                    SettingsRow("Check for updates now") {
                        Button("Check…") { updater.check() }.disabled(!updater.canCheck)
                    }
                }
            }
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
                             options: [128, 256, 512, 1024, 2048], title: { String(localized: "\($0) tokens", comment: "Reply token budget option, e.g. 512 tokens") })
            }
            SettingsRow("Unload on-device model after", footnote: "Rick keeps the last conversation warm while idle and lets it go sooner when memory runs low.") {
                SettingsMenu(selection: Binding(get: { core.settingsFile.value.modelIdleMinutes }, set: { value in report.perform { try await core.setModelIdleMinutes(value) } }),
                             options: [5, 10, 30, 60, 240], title: Self.duration)
            }
        }
        SettingsSection("Tools") {
            SettingsRow("Open ~/.rick in Finder", footnote: "Your settings and tool connections are plain files in this folder. You can edit them by hand, and changes apply while Rick is running.") {
                Button("Open") { NSWorkspace.shared.open(core.home.root) }
            }
            SettingsRow("Set up Rick", footnote: "Walks through the model, permissions and a first message again.") {
                Button("Open") { OnboardingWindow.shared.show() }
            }
        }
        Text(Self.versionLine).settingsFootnote()
    }

    private static let versionLine = ["Rick", (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { String(localized: "Version \($0)") }, "macOS 27+"]
        .compactMap { $0 }.joined(separator: " · ")

    private static func duration(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }
}

private struct PrivacySettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            approvals
            if ShellSandbox.isAvailable { shellSandbox }
            SentinelSettingsView(core: core)
            RememberedPermissionsView(core: core)
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                SystemAccessSection(title: "System access")
                Text("Computer use is always available. Rick never types into password fields. In Ask once mode it asks before the first action in each app and before anything that looks destructive; in Auto mode it does not ask. Stop ends a task, and Command–Escape stops everything.")
                    .settingsFootnote()
                SettingsToggle("Use real mouse and keyboard when needed",
                               footnote: "Rick tries every action in the background first and checks that something changed. If nothing did, or the app ignores background input as Chrome and Electron apps do, it brings the app to the front and uses your own mouse and keyboard, and your pointer stays where it ends. It stops if you touch them. Turn this off to keep Rick in the background; an action the app ignores is then reported instead of retried.",
                               isOn: Binding(get: { core.settingsFile.value.computerRealPointer }, set: { value in report.attempt { try core.setComputerRealPointer(value) } }))
            }
            SettingsSection("Browser") {
                SettingsToggle("Use a copy of my browser logins",
                               footnote: "Rick's browser starts from a copy of your last-used browser profile's cookies and logins, so pages you are already signed in to stay signed in. Your own browser is never touched. Turning this off deletes the copy.",
                               isOn: Binding(get: { core.settingsFile.value.browserUseRealProfile }, set: { value in report.perform { try await core.setBrowserUseRealProfile(value) } }))
                if core.settingsFile.value.browserUseRealProfile { BrowserConsentView(core: core) }
            }
            TimeTravelSettingsView(core: core)
            DataSettingsView(core: core)
            DiagnosticsSettingsView(core: core)
        }
    }

    private var approvals: some View {
        let mode = core.settingsFile.value.approvalMode
        return SettingsSection("Approvals") {
            RickSegmented(label: "Approvals", options: [ApprovalMode.askOnce, .auto], selection: Binding(get: { mode }, set: { value in report.attempt { try core.setApprovalMode(value) } }),
                          title: { $0 == .askOnce ? String(localized: "Ask once") : String(localized: "Auto") })
            (mode == .askOnce
                 ? Text("Rick asks the first time. Choose Always allow on a card and it does not ask for that same action again. Routines that run while you are away still decline anything that needs an answer.")
                 : Text("Rick never asks, even for shell commands, sends, deletes, computer use and routines that run while you are away. Only the hard blocks, such as sudo or erasing a disk, still stop it. Every action is still logged."))
                .settingsFootnote(mode == .auto ? .rickWarning : .rickTextTertiary)
        }
    }

    private var shellSandbox: some View {
        SettingsSection("Shell") {
            SettingsToggle("Run shell commands in a sandbox",
                           footnote: "After you approve a command, macOS confines it: it can write only in its working folder and the temp folders, never in credential folders, and it has no network unless the command needs one. Reading is not restricted. This relies on a macOS tool Apple has deprecated, and a command can still act through another app, so it narrows mistakes but is not a guarantee. The approval card is still your main protection.",
                           isOn: Binding(get: { core.settingsFile.value.shellSandbox }, set: { value in report.attempt { try core.setShellSandbox(value) } }))
        }
    }
}

private struct TimeTravelSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        let settings = core.settingsFile.value
        SettingsSection("Time Travel") {
            SettingsToggle("Remember my screen",
                           footnote: "Rick keeps screenshots of what you do and the text on them, only on this Mac, so you can scroll back and search. It skips password managers, banks and private windows, and blanks card numbers, keys and passwords from the text.",
                           isOn: Binding(get: { settings.timelineEnabled }, set: { value in
                               report.attempt { try core.setTimelineEnabled(value) }
                               if value, SystemAccess.screenRecording.status != .allowed { Task { await SystemAccess.screenRecording.request() } }
                           }))
            SettingsToggle("Pause", footnote: "Stops capturing until you turn this off. It stays paused after Rick restarts.",
                           isOn: Binding(get: { settings.timelinePaused }, set: { value in report.attempt { try core.setTimelinePaused(value) } }))
            SettingsToggle("Hide email addresses in captured text", footnote: "Screenshots still show them.",
                           isOn: Binding(get: { settings.timelineRedactEmails }, set: { value in report.attempt { try core.setTimelineRedactEmails(value) } }))
            SettingsToggle("Show website icons",
                           footnote: "Rick asks each site you browsed for its own icon, over https and never through a third-party service, so that site sees a request from this Mac. Off: the browser's icon shows instead.",
                           isOn: Binding(get: { settings.timelineSiteIcons }, set: { value in report.attempt { try core.setTimelineSiteIcons(value) } }))
            SettingsToggle("Summarize my screen by the hour",
                           footnote: "Summaries are made on this Mac by Apple's on-device model.",
                           isOn: Binding(get: { settings.timelineDigest }, set: { value in report.attempt { try core.setTimelineDigest(value) } }))
            SettingsToggle("Describe screenshots on this Mac",
                           footnote: "Apple's on-device model looks at occasional screenshots of windows with little text, like video or design apps, to make Time Travel searchable. Nothing leaves this Mac. Needs the summaries above.",
                           isOn: Binding(get: { settings.timelineCaptions }, set: { value in report.attempt { try core.setTimelineCaptions(value) } }))
                .disabled(!settings.timelineDigest)
            SettingsRow("Capture effort", footnote: "Automatic follows the power source, Low Power Mode and how hot the Mac is. Performance captures most often and keeps sharper screenshots. Saver captures least and keeps smaller ones. A hot Mac also pauses text reading from images and compacts in smaller steps.") {
                SettingsMenu(selection: Binding(get: { settings.timelinePowerProfile }, set: { value in report.attempt { try core.setTimelinePowerProfile(value) } }),
                             options: TimelinePowerProfile.allCases, title: Self.title)
            }
            SettingsToggle("Let cloud models search my screen history",
                           footnote: "Off: when a chat could be answered by Apple's Private Cloud Compute or a cloud provider, Rick keeps the timeline tools out of it. On: those chats can use them, and each read asks you first. Anything the tools already returned in a chat is sent along if you later switch it to a cloud model.",
                           footnoteColor: settings.timelineCloudAccess ? .rickWarning : .rickTextTertiary,
                           isOn: Binding(get: { settings.timelineCloudAccess }, set: { value in report.attempt { try core.setTimelineCloudAccess(value) } }))
            SettingsToggle("Offer to record meetings",
                           footnote: "When a call starts in Zoom, Teams, FaceTime, Meet and similar apps, Rick asks before it records, every time. It records your microphone and the call app's sound, then writes a transcript, a summary and action items on this Mac. macOS asks for Microphone access now and for System Audio Recording the first time a meeting records.",
                           isOn: Binding(get: { settings.meetingsEnabled }, set: { value in
                               report.attempt { try core.setMeetingsEnabled(value) }
                               if value, SystemAccess.microphone.status != .allowed { Task { await SystemAccess.microphone.request() } }
                           }))
            if settings.meetingsEnabled {
                SettingsRow("A meeting recorded only my side", footnote: "Allow Rick under Screen & System Audio Recording in System Settings, then record the next meeting.") {
                    Button("Open System Settings") { NSWorkspace.shared.open(SystemAccess.systemAudio.settings) }
                }
            }
            excluded(settings.timelineExcludedApps)
        }
    }

    @ViewBuilder private func excluded(_ apps: [String]) -> some View {
        SettingsRow("Never capture these apps", footnote: apps.isEmpty ? "Rick also skips password managers and banking apps without being told." : nil) {
            Button("Add app…", action: chooseApp)
        }
        ForEach(apps, id: \.self) { bundleID in
            let name = Self.name(of: bundleID)
            HStack(spacing: RickSpacing.md) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(name ?? bundleID).font(.rickRow).lineLimit(1)
                    if name != nil { Text(bundleID).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
                Button("Remove", role: .destructive) { report.attempt { try core.includeInTimeline(bundleID) } }
            }
        }
    }

    private static func name(of bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.deletingPathExtension().lastPathComponent
    }

    private static func title(_ profile: TimelinePowerProfile) -> String {
        switch profile {
        case .auto: String(localized: "Automatic")
        case .performance: String(localized: "Performance")
        case .balanced: String(localized: "Balanced")
        case .saver: String(localized: "Saver")
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose an app Rick should never capture.")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return report.fail(String(localized: "That app has no bundle identifier, so Rick cannot recognize its windows.")) }
            report.attempt { try core.excludeFromTimeline(bundleID) }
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
        if core.voiceEnabled, !accessibility { return String(localized: "Accessibility is off, so hold to talk works only while Rick is in front.") }
        switch microphone {
        case .denied: return String(localized: "Microphone access is off for Rick.")
        case .restricted: return String(localized: "Microphone access is restricted on this Mac.")
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if let missingPermission {
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: "\(missingPermission)", tone: .warning)
                    Spacer(minLength: 0)
                    Button("Privacy", action: showPrivacy)
                }.font(.rickCaption)
            }
            SettingsSection("Talk") {
                SettingsToggle("Voice",
                               footnote: "Turns on talking to Rick and hearing it back, including tap to talk, hands free and spoken replies. To talk, hold \(core.voiceKey.label) alone for a moment, speak, then let go to send. Esc cancels, and pressing any other key during the hold abandons it. Dictation runs on this Mac.",
                               isOn: Binding(get: { core.voiceEnabled }, set: { save(enabled: $0, key: core.voiceKey) }))
                SettingsRow("Key") {
                    SettingsMenu(selection: Binding(get: { core.voiceKey }, set: { save(enabled: core.voiceEnabled, key: $0) }),
                                 options: PushToTalkKey.allCases, title: \.label)
                }.disabled(!core.voiceEnabled)
                Group {
                    SettingsToggle("Tap to talk",
                                   footnote: "Tap \(core.voiceKey.label) once to listen without holding it. Rick sends when you pause, and another tap sends early. Tapping while Rick speaks cuts it off. Esc cancels.",
                                   isOn: option(\.handsFreeEnabled))
                }.disabled(!core.voiceEnabled)
            }
            SettingsSection("Hands free") {
                if !core.voiceEnabled { Text("Turn on Voice above to use hands free.").settingsFootnote() }
                Group {
                    SettingsToggle("Say \"Hey Rick\"",
                                   footnote: "Rick listens for its name while you are not talking, and starts listening when it hears it. macOS shows its microphone dot the whole time. Nothing is transcribed until someone speaks, the audio stays on this Mac, and none of it is saved or sent. Rick pauses while it speaks, while you talk, and while the Mac sleeps or the screen is locked.",
                                   isOn: ambientOption(\.wakeWordEnabled))
                    if core.settingsFile.value.wakeWordEnabled, let ambient = core.ambient {
                        SettingsRow("Wake word activity", footnote: ambient.falseTriggers == 0 ? nil : "Speech without the phrase: \(ambient.falseTriggers)") {
                            Text("Woke \(ambient.wokeToday) times today").font(.rickCaption)
                        }
                    }
                    SettingsToggle("Speak over Rick",
                                   footnote: "Start talking while Rick speaks and it stops and listens. Rick's own voice is cancelled out of the microphone where this Mac supports it. Otherwise a loud room or loud speakers can fool it, so keep the volume moderate.",
                                   isOn: ambientOption(\.bargeInEnabled))
                    if let line = listenerStatus { StatusLabel(text: "\(line.text)", tone: line.tone, symbol: line.symbol).accessibilityElement(children: .combine) }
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
                        RickStepper(label: "Pause before sending", value: option(\.endpointMs), range: 500...2000, step: 50, format: { String(localized: "\($0) ms", comment: "Milliseconds") })
                    }
                    SettingsRow("Listen for", footnote: "How long a follow-up may take to start.") {
                        RickStepper(label: "Listen for", value: option(\.conversationWindowSeconds), range: 3...15, format: { String(localized: "\($0) s", comment: "Seconds, abbreviated") })
                    }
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
                           footnote: "A more natural voice that runs on this Mac. Without it, or if it fails, the system voice speaks.",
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
                    Text("Download \(NeuralVoiceModel.downloadBytes.formatted(.byteCount(style: .file))) from huggingface.co and keep it on this Mac? Nothing downloads until you press Download.")
                        .settingsFootnote(.rickTextSecondary)
                    Button("Download") { model.download() }
                }
                if case .failed(let message) = model.state { StatusLabel(text: "\(message)", tone: .error) }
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

    /// A switch for the wake word or for speaking over Rick. Turning one on asks for the microphone when it has not been asked about yet.
    private func ambientOption(_ path: WritableKeyPath<RickSettings, Bool>) -> Binding<Bool> {
        Binding(get: { core.settingsFile.value[keyPath: path] }, set: { on in
            report.attempt { try core.setVoiceOption { $0[keyPath: path] = on } }
            guard on, microphone == .notDetermined else { return }
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                microphone = AVCaptureDevice.authorizationStatus(for: .audio)
            }
        })
    }

    /// What the always-on microphone is doing, or nil when neither switch is on.
    private var listenerStatus: (text: String, tone: SettingsTone, symbol: String?)? {
        let settings = core.settingsFile.value
        guard settings.wakeWordEnabled || settings.bargeInEnabled, let ambient = core.ambient else { return nil }
        switch ambient.status {
        case .off: return nil
        case .listening:
            let line = settings.wakeWordEnabled ? String(localized: "Listening for Hey Rick.") : String(localized: "Listening for you while Rick speaks.")
            let mode = core.handsFree.bargeIn ? ambient.bargeInMode.map { $0 == .cancelling ? String(localized: "Echo cancellation on.") : String(localized: "Basic barge-in.") } : nil
            return ([line, mode].compactMap { $0 }.joined(separator: " "), .success, "mic.fill")
        case .paused(let reason): return (reason, .neutral, "pause.circle")
        case .unavailable(let reason): return (reason, .warning, nil)
        }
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
            case .thisMac: String(localized: "This Mac")
            case .appleCloud: String(localized: "Apple Cloud")
            case .yourKey: String(localized: "Your key")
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
        case "off": String(localized: "Off")
        case "apple": "Apple Image Playground"
        default: CloudProvider(rawValue: output).map(title) ?? output
        }
    }

    static func title(inputRoute: String) -> String {
        switch inputRoute {
        case "same": String(localized: "Same as chat")
        case "apple": "Apple Intelligence"
        default: CloudProvider(rawValue: inputRoute).map(title) ?? inputRoute
        }
    }

    static func title(_ effort: Effort) -> String {
        switch effort {
        case .default: String(localized: "Fast", comment: "Reasoning level: the quickest")
        case .off: String(localized: "Off", comment: "Reasoning level")
        case .low: String(localized: "Low", comment: "Reasoning level")
        case .medium: String(localized: "Medium", comment: "Reasoning level")
        case .high: String(localized: "High", comment: "Reasoning level")
        }
    }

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

    /// `same`, This Mac, Apple Cloud once it is allowed, then each connected provider; the stored choice stays on the list even when it no longer qualifies.
    static func helperTargets(connected: [CloudProvider], privateCloud: Bool, current: String) -> [String] {
        let all = ["same", "local"] + (privateCloud ? ["pcc"] : []) + connected.map(\.rawValue)
        return all.contains(current) ? all : all + [current]
    }

    /// What the first Helpers menu shows for a choice: `same`, `local`, `pcc`, or a provider's name.
    static func helperTarget(_ choice: HelperChoice) -> String {
        if case .cloud(let provider, _) = choice { provider.rawValue } else { choice.setting }
    }

    /// A pick from the first Helpers menu. A provider starts on `model`, which is the one the chat uses for it.
    static func helperChoice(target: String, model: String) -> HelperChoice {
        CloudProvider(rawValue: target).map { HelperChoice.cloud($0, model: model) } ?? HelperChoice(setting: target)
    }

    static func title(helper target: String) -> String {
        switch target {
        case "same": String(localized: "Same as chat")
        case "local": String(localized: "This Mac")
        case "pcc": String(localized: "Apple Cloud")
        default: CloudProvider(rawValue: target).map(title) ?? target
        }
    }

    /// What the person should know about the Helpers choice right now: that it is not usable and the jobs follow the chat, or that the jobs that read images follow the chat.
    static func helperNotes(_ choice: HelperChoice, usable: Bool, readsImages: Bool) -> [String] {
        guard choice != .same else { return [] }
        guard usable else { return [String(localized: "\(title(helper: helperTarget(choice))) is not available, so helpers follow the chat.")] }
        return readsImages ? [] : [String(localized: "Screen reading, desktop tasks and their checks need a model that reads images, so they follow the chat.")]
    }

    /// Fast is the quickest level, so that level is not listed a second time beside it.
    static func choices(_ levels: [Effort]) -> [Effort] {
        guard levels.contains(.default) else { return levels }
        let quickest = Effort.quickest(of: levels)
        return levels.filter { $0 == .default || $0 != quickest }
    }

    /// A stored level the model no longer offers shows as Fast, the default level.
    static func shown(_ stored: Effort, levels: [Effort]) -> Effort { levels.contains(stored) ? stored : .default }

    /// Why the chosen image output cannot draw yet, or nil. Apple's runs on this Mac.
    static func imageOutputNote(_ output: String, connected: Bool) -> String? {
        guard let provider = CloudProvider(rawValue: output), !connected else { return nil }
        return String(localized: "Connect \(title(provider)) to draw with it.")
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
                RickSegmented(label: "Model source", options: ModelsPane.Source.allCases, selection: Binding(get: { source }, set: choose), title: \.title)
                switch source {
                case .thisMac: OnDeviceModelStatus(core: core)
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
            if source != .thisMac || core.allowsPrivateCloud || CloudProvider.allCases.contains(where: core.isConnected) { HelperSettingsView(core: core) }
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

    private var appleCloud: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Apple's own servers answer when you pick this, and also step in when a request is too large for this Mac or your provider fails.")
                .settingsFootnote(.rickTextSecondary)
            SettingsToggle("Use Apple Private Cloud", footnote: "\(ModelRouter.pccNote)",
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

/// What Apple's on-device model is and whether this Mac can run it, with a way to check again or turn Apple Intelligence on.
struct OnDeviceModelStatus: View {
    @Bindable var core: RickCore

    var body: some View {
        let status = core.modelStatus
        let facts = [core.supportsImages ? String(localized: "Reads images") : String(localized: "Text only"), core.contextSize.map { String(localized: "\($0.formatted()) token window") }].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                Image(systemName: "apple.intelligence").font(.rickIcon).foregroundStyle(Color.rickAccent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(core.modelName).font(.rickRow)
                    StatusLabel(text: "\(status.title)", tone: status.isAvailable ? .success : .warning)
                    Text(status.isAvailable ? facts : status.detail).settingsFootnote()
                }
                Spacer(minLength: RickSpacing.sm)
                Button("Check again") { core.refreshModelStatus() }
            }
            if !status.isAvailable { Button("Open Apple Intelligence Settings") { openAppleIntelligenceSettings() } }
            if core.routePreference == .auto { Text("Automatic (set from the command line)").settingsFootnote(.rickTextSecondary) }
        }
    }
}

struct KeySetupView: View {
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
                    SecureField(provider.keyRequired ? String(localized: "API key") : String(localized: "API key (optional)"), text: $key).rickField().onSubmit(connect)
                    Button("Connect", action: connect).disabled(!canConnect)
                }
                let destination = provider == .custom ? provider.host(entered: addressText.wrappedValue) : provider.company
                (provider.keyRequired
                    ? Text("Connecting sends your messages, and anything Rick reads for a task, to \(destination). Summaries of long chats, skill reviews, screen reading and desktop tasks go there too when the chat or Helpers points to it. Your key stays in your Keychain.")
                    : Text("Connecting sends your messages, and anything Rick reads for a task, to \(destination). Summaries of long chats, skill reviews, screen reading and desktop tasks go there too when the chat or Helpers points to it."))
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
            if let problem = provider.addressProblem(entered: addressText.wrappedValue) { StatusLabel(text: "\(problem)", tone: .error) }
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

struct ModelChoiceView: View {
    @Bindable var core: RickCore
    let provider: CloudProvider
    @Environment(\.settingsReport) private var report
    @State private var listing: [ListedModel] = []
    @State private var listingIdentity: String?
    @State private var loading = false
    @State private var loadTicket: UUID?
    @State private var listWasRead = true
    @State private var refreshed = false
    @State private var search = ""
    @State private var viewport: CGFloat?

    private var identity: String { "\(core.isConnected(provider)) \(core.baseURL(for: provider))" }

    var body: some View {
        let current = core.cloudModel(for: provider)
        let found = CloudModelPicker.sections(provider, listed: listing, current: current, matching: search)
        let typed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let levels = ModelsPane.choices(Effort.levels(provider: provider.rawValue, modelID: current))
        SettingsSection("Model", actionTitle: loading ? "Loading…" : "Refresh") { if !loading { Task { await load(refresh: true) } } }
        content: {
            TextField("Search, or type a model id", text: $search).rickField().autocorrectionDisabled()
                .onSubmit { if let model = CloudModelPicker.submitted(found.recommended + found.others, typed: search) { choose(model.id) } }
            if !typed.isEmpty, !(found.recommended + found.others).contains(where: { $0.id == typed }) {
                Button { choose(typed) } label: { Text("Use “\(typed)”").lineLimit(1).truncationMode(.middle) }.font(.rickCaption)
            }
            if !loading, !listWasRead {
                StatusLabel(text: provider == .custom ? "Couldn’t read the model list. Check the address and your connection, then Refresh, or type the model id."
                                                      : "Couldn’t read this provider’s model list, so these are its built-in models. Check your connection, then Refresh.", tone: .warning)
            } else if !loading, refreshed {
                StatusLabel(text: "Model list updated.", tone: .success)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    if found.recommended.isEmpty && found.others.isEmpty && typed.isEmpty {
                        (loading ? Text("Loading models…") : Text("No models listed. Type the model id.")).settingsFootnote()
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
                    RickSegmented(label: "Thinking", options: levels, selection: Binding(get: { ModelsPane.shown(core.reasoningEffort(for: provider.rawValue), levels: levels) },
                                                                      set: { value in report.attempt { try core.setReasoningEffort(value, for: provider.rawValue) } }),
                                  title: { ModelsPane.title($0) })
                    Text("Fast answers quickest. Higher levels think longer before answering.").settingsFootnote()
                }
            }
        }
        .task(id: identity) { await load() }
    }

    @ViewBuilder private func group(_ models: [ListedModel], title: LocalizedStringKey?, current: String) -> some View {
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
        loading = true; refreshed = false
        defer { if loadTicket == ticket { loading = false } }
        let found = await core.listing(provider, refresh: refresh)
        guard !Task.isCancelled, loadTicket == ticket, identity == now else { return }
        listing = found.models
        listingIdentity = now
        listWasRead = found.read
        refreshed = refresh && listWasRead
        if refresh { AccessibilityNotification.Announcement(listWasRead ? String(localized: "Model list updated.") : String(localized: "Couldn’t read the model list.")).post() }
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

private struct HelperSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var listed: [ListedModel] = []

    var body: some View {
        let choice = core.helperChoice
        let target = ModelsPane.helperTarget(choice)
        let usable = switch choice {
        case .same, .local: true
        case .pcc: core.allowsPrivateCloud
        case .cloud(let provider, _): core.isConnected(provider)
        }
        SettingsSection("Helpers") {
            SettingsRow("Helper model", footnote: "Helpers get summaries of long chats, without Time Travel and meeting details unless Time Travel cloud access is on, and live screenshots for screen reading and desktop tasks. Same as chat sends them wherever the chat goes.") {
                SettingsMenu(selection: Binding(get: { target }, set: { value in report.attempt { try core.setHelperChoice(ModelsPane.helperChoice(target: value, model: CloudProvider(rawValue: value).map(core.cloudModel) ?? "")) } }),
                             options: ModelsPane.helperTargets(connected: CloudProvider.allCases.filter(core.isConnected), privateCloud: core.allowsPrivateCloud, current: target), title: { ModelsPane.title(helper: $0) })
            }
            if case .cloud(let provider, let model) = choice {
                let found = CloudModelPicker.sections(provider, listed: listed, current: model, matching: "")
                SettingsRow("Model") {
                    SettingsMenu(selection: Binding(get: { model }, set: { id in report.attempt { try core.setHelperChoice(.cloud(provider, model: id)) } }),
                                 options: (found.recommended + found.others).map(\.id), title: { ModelName($0).title })
                }
            }
            ForEach(ModelsPane.helperNotes(choice, usable: usable, readsImages: core.helperReadsImages()), id: \.self) { Text($0).settingsFootnote() }
        }
        .task(id: target) {
            listed = []
            guard let provider = CloudProvider(rawValue: target), core.isConnected(provider) else { return }
            let found = await core.listing(provider)
            if !Task.isCancelled { listed = found.models }
        }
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
                                     title: { $0.isEmpty ? String(localized: "Default") : ModelName($0).title })
                    }
                }
                if let note = ModelsPane.imageOutputNote(output, connected: connected) { StatusLabel(text: "\(note)", tone: .warning) }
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
                            SettingsToggle("\(skill.name)", footnote: "\(skill.description)", footnoteColor: .rickTextSecondary,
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
                            SettingsToggle("\(server.name)", footnote: "\(server.transport.rawValue) · MCP \(server.protocolVersion)",
                                           isOn: Binding(get: { server.enabled }, set: { value in report.perform { try await core.setMCPEnabled(server.name, value) } }))
                            Button(testing.contains(server.name) ? LocalizedStringKey("Testing…") : "Test") {
                                testing.insert(server.name)
                                Task { await core.testMCP(server.name); testing.remove(server.name) }
                            }.disabled(!server.enabled || testing.contains(server.name))
                            Button { report.perform { try await core.removeMCP(server.name) } } label: { Image(systemName: "trash") }
                                .buttonStyle(.rick(.ghost, size: .bare)).help("Remove connection")
                        }
                        if let status = core.mcpStatus[server.name] { StatusLabel(text: "\(status.text)", tone: Self.tone(of: status)) }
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
            SandboxSettingsView(core: core)
            RoutinesSettingsView(core: core)
        }
        .onChange(of: core.extensionError, initial: true) { if let message = core.extensionError { report.fail(message); core.extensionError = nil } }
        .task { await core.refreshSkills() }
        .confirmationDialog("Remove this imported skill?", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            if let name = pendingRemoval { Button("Remove \(name)", role: .destructive) { report.perform { try await core.removeSkill(name) }; pendingRemoval = nil } }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }
    }
    private static func tone(of status: MCPTestStatus) -> SettingsTone {
        switch status {
        case .connected: .success
        case .connecting: .neutral
        case .failed: .error
        }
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

func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}
