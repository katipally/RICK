import AppKit
import AVFoundation
import RChat
import RComputer
import RHome
import RModels
import RTools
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
        case .brain: SettingsPage { BrainSettingsView(core: core) }
        case .voice: SettingsPage { VoiceSettingsView(core: core, showPrivacy: { select(.privacy) }) }
        case .privacy: SettingsPage { PrivacySettingsView(core: core) }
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
        LazyVStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Custom instructions") { instructions }
            SettingsSection {
                answering
                SettingsToggle("Notify me about background tasks",
                               footnote: "A banner when a task finishes, fails, stops at its limit or needs you, while the notch is closed. An approval banner can allow a low-risk action once; anything risky only opens Rick. Turn Rick on in System Settings > Notifications if macOS blocks it.",
                               isOn: Binding(get: { core.notifyTaskUpdates }, set: { value in report.attempt { try core.setNotifyTaskUpdates(value) } }))
                SettingsToggle("Suggest things to remember",
                               footnote: "After a reply, Rick may offer to remember a lasting fact you stated about yourself, such as a pet's name. It reads only your own words, on this Mac. With Learn automatically off, nothing is saved until you say Yes.",
                               isOn: Binding(get: { core.memorySuggestions }, set: { value in report.attempt { try core.setMemorySuggestions(value) } }))
                SettingsToggle("Learn automatically",
                               footnote: "Rick saves everyday facts you state about yourself without asking, and with a Side jobs model chosen in Settings, Brain, keeps rules from your corrections. Health, money, legal, home location and other people's private details still ask first. See and undo it all in Routines, Memory.",
                               isOn: Binding(get: { core.learnAutomatically }, set: { value in report.attempt { try core.setLearnAutomatically(value) } }))
                SettingsRow("New conversation", footnote: "Each day keeps one main chat a day. Side chats never split. Earlier chats stay in Chats.") {
                    SettingsMenu(selection: Binding(get: { core.sessionGapMinutes }, set: { value in report.perform { try await core.setSessionGap(value) } }),
                                 options: [0, 5, 15, 30, 60, 240], title: { $0 == 0 ? String(localized: "Each day") : String(localized: "After \(Self.duration($0))") })
                }
                if core.sessionGapMinutes == 0 {
                    SettingsRow("Day starts at", footnote: "Messages before this hour stay in the previous day's chat.") {
                        SettingsMenu(selection: Binding(get: { core.dayStartHour }, set: { value in report.perform { try await core.setDayStartHour(value) } }),
                                     options: [0, 3, 4, 5, 6], title: Self.hour)
                    }
                }
            }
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

    private var answering: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("When Rick answers").font(.rickBody).foregroundStyle(Color.rickTextPrimary)
            RickSegmented(label: "When Rick answers", options: [false, true], selection: Binding(get: { core.autoOpenOnAnswer }, set: { value in report.attempt { try core.setAutoOpenOnAnswer(value) } }),
                          title: { $0 ? String(localized: "Open panel") : String(localized: "Pill first") })
            Text("Pill first shows the answer in the pill under the notch. Open panel also opens the notch, without taking the keyboard, once Rick has finished an answer to something you typed (or an answer with a card or picture), and closes it again if you leave it alone. Answers to your voice always come in the pill. While Rick works, only the pill shows it.").settingsFootnote()
        }
    }

    @ViewBuilder private var instructions: some View {
        TextEditor(text: $draft.instructions).font(.rickBody).writingToolsBehavior(.complete).frame(height: RickSize.editor)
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
        SettingsSection("Search") {
            FileSearchSettingsView(core: core)
        }
        SettingsSection("Replies") {
            SettingsToggle("Show details", footnote: "Shows steps, thinking and which model answered under each reply. Also in the right-click menu on a reply.", isOn: $showDetails)
        }
        SettingsSection("Tools") {
            SettingsRow("Open ~/.rick in Finder", footnote: "Your settings and tool connections are plain files in this folder. You can edit them by hand, and changes apply while Rick is running.") {
                Button("Open") { NSWorkspace.shared.open(core.home.root) }
            }
            SettingsRow("Set up Rick", footnote: "Walks through the model, permissions and a first message again.") {
                Button("Open") { OnboardingLauncher.shared.show() }
            }
        }
        Text(Self.versionLine).settingsFootnote()
    }

    private static let versionLine = ["Rick", (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { String(localized: "Version \($0)") }, "macOS 27+"]
        .compactMap { $0 }.joined(separator: " · ")

    private static func hour(_ hour: Int) -> String {
        (Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now) ?? .now).formatted(date: .omitted, time: .shortened)
    }

    private static func duration(_ minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }
}

private struct SensitiveAppsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var entry = ""

    var body: some View {
        let added = core.settingsFile.value.sensitiveApps
        SettingsSection("Sensitive apps") {
            Text("Rick already treats password managers, banks, brokerages, crypto apps, terminals and Shortcuts as sensitive. It asks before acting in them and never captures them or reads their windows. Add more by bundle ID.").settingsFootnote()
            ForEach(added, id: \.self) { id in
                HStack(spacing: RickSpacing.md) {
                    Text(id).font(.rickRow).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(id)
                    Spacer(minLength: 0)
                    Button("Remove", role: .destructive) { report.attempt { try core.setSensitiveApps(added.filter { $0 != id }) } }
                        .accessibilityLabel("Remove \(id)")
                }
            }
            HStack(spacing: RickSpacing.sm) {
                RickTextField("com.example.app", text: $entry, autocorrects: false) { add(entry) }
                Button("Add") { add(entry) }.disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
                let running = Self.running(excluding: added)
                Menu("Running apps") {
                    ForEach(running, id: \.id) { app in Button(app.name) { add(app.id) } }
                }.fixedSize().disabled(running.isEmpty)
            }
        }
    }

    private static func running(excluding added: [String]) -> [(id: String, name: String)] {
        let taken = Set(added.map { $0.lowercased() })
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, !taken.contains(id.lowercased()), id != Bundle.main.bundleIdentifier else { return nil }
            return (id, app.localizedName ?? id)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func add(_ raw: String) {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = core.settingsFile.value.sensitiveApps
        guard !id.isEmpty, !current.contains(id) else { entry = ""; return }
        report.attempt { try core.setSensitiveApps(current + [id]) }
        if report.message == nil { entry = "" }
    }
}

private struct PrivacySettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RickSpacing.lg) {
            approvals
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                SystemAccessSection(title: "System access")
                Text("Rick never types into password fields. Unless you let Rick act freely until you quit, it asks before anything that looks destructive and before sensitive apps. Stop ends a task, and Command–Escape stops everything.")
                    .settingsFootnote()
                SettingsToggle("Let Rick control apps",
                               footnote: "Rick works in an app in the background first and checks that something changed. If nothing did, it brings the app to the front and uses your own mouse and keyboard, after you have been idle for 3 seconds, and stops if you touch them. While this is off, Rick does not operate apps at all.",
                               isOn: Binding(get: { core.settingsFile.value.appControl }, set: { value in report.attempt { try core.setAppControl(value) } }))
                SettingsToggle("Give me 5 seconds to cancel",
                               footnote: "When you chat with Rick and it is about to send, post or delete something you already allowed, a countdown shows in the notch first. Click Cancel, press Escape or say stop to call it off. Tasks and routines run without it.",
                               isOn: Binding(get: { core.settingsFile.value.cancelWindow }, set: { value in report.attempt { try core.setCancelWindow(value) } }))
                SettingsToggle("Tell Rick what I am looking at",
                               footnote: "Each message carries the front app, its window title, any text you have selected and, in a browser, the page address. A spoken message can also carry a screenshot of that window when the model reads images. Clipboard is never included. Sensitive apps share only their name, and Rick never captures them.",
                               isOn: Binding(get: { core.settingsFile.value.frontContext }, set: { value in report.attempt { try core.setFrontContext(value) } }))
            }
            SensitiveAppsView(core: core)
            SettingsSection("Browser") {
                SettingsToggle("Use a copy of my browser logins",
                               footnote: "Rick's browser starts from a copy of your last-used browser profile's cookies and logins, so pages you are already signed in to stay signed in. Your own browser is never touched. Turning this off deletes the copy.",
                               isOn: Binding(get: { core.settingsFile.value.browserUseRealProfile }, set: { value in report.perform { try await core.setBrowserUseRealProfile(value) } }))
                if core.settingsFile.value.browserUseRealProfile { BrowserConsentView(core: core) }
                BrowserExtensionView(core: core)
            }
            RememberedPermissionsView(core: core)
            SourcesSettingsView(core: core)
            DataSettingsView(core: core)
            SettingsDisclosure("Advanced") {
                SentinelSettingsView(core: core)
                DiagnosticsSettingsView(core: core)
            }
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
}

private struct RememberedPermissionsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var grants: [ApprovalGrant] = []
    @State private var confirmingReset = false

    private func app(_ scope: String) -> String {
        let id = scope.hasPrefix("front:") ? String(scope.dropFirst(6)) : scope
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func place(_ scope: String?, tool: String) -> String {
        guard let scope else { return tool == "computer" ? String(localized: "Any app") : tool == "browse" ? String(localized: "Any site") : String(localized: "Everywhere") }
        return tool == "computer" ? app(scope) : scope.hasPrefix("/") ? (scope as NSString).abbreviatingWithTildeInPath : scope
    }

    var body: some View {
        let refused = core.settingsFile.value.neverAllow.map(RememberedPermission.init)
        let remembered = core.settingsFile.value.alwaysAllow.map(RememberedPermission.init)
        SettingsSection("Remembered permissions", actionTitle: remembered.isEmpty && refused.isEmpty && grants.isEmpty ? nil : "Reset all", action: { confirmingReset = true }) {
            if remembered.isEmpty && refused.isEmpty && grants.isEmpty {
                Text("Nothing yet. Always allow, Never and Allow for 1 hour on an approval card add it here, and Rick asks again once you remove it.").settingsFootnote()
            }
            ForEach(refused) { entry in
                let title = entry.title.isEmpty ? entry.key : entry.title
                row(title: title, detail: Text("Never, \(place(entry.scope, tool: entry.tool))"), warn: false, help: entry.key) { report.attempt { try core.forgetPermission(entry.key) } }
            }
            ForEach(remembered) { entry in
                let title = entry.title.isEmpty ? entry.key : entry.title
                row(title: title, detail: Text(place(entry.scope, tool: entry.tool)), warn: entry.risk?.isHighStakes == true, help: entry.key) { report.attempt { try core.forgetPermission(entry.key) } }
            }
            ForEach(grants) { grant in
                let title = ApprovalGrant.plainName(tool: grant.tool, action: grant.action)
                let detail = grant.isScoped ? (grant.paths + grant.domains + grant.recipients).map { place($0, tool: grant.tool) }.joined(separator: ", ") : place(nil, tool: grant.tool)
                row(title: title, detail: grant.lifetime.end.map { Text("\(detail), \(Text($0, style: .relative)) left") } ?? Text(detail), warn: grant.ceiling.isHighStakes, help: grant.id) {
                    core.approver.revokeGrant(grant.id); grants = core.approver.standingGrants
                }
            }
        }
        .task { grants = core.approver.standingGrants }
        .heldConfirmationDialog("Reset all remembered permissions?", isPresented: $confirmingReset) {
            Button("Reset all", role: .destructive) {
                report.attempt { try core.forgetAllPermissions() }
                grants.forEach { core.approver.revokeGrant($0.id) }
                grants = core.approver.standingGrants
            }
        } message: { Text("Rick will ask again for each of them.") }
    }

    private func row(title: String, detail: Text, warn: Bool, help: String, remove: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(title).font(.rickRow).lineLimit(2)
                detail.font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3).truncationMode(.middle)
                if warn { Text("High risk").settingsFootnote(.rickWarning) }
            }
            Spacer(minLength: 0)
            Button("Remove", role: .destructive, action: remove).accessibilityLabel("Remove \(title)")
        }.help(help)
    }
}

private struct DictationShortcutsEditor: View {
    @Bindable var core: RickCore
    @State private var trigger = ""
    @State private var expansion = ""
    @State private var editing: Int?
    @Environment(\.settingsReport) private var report

    private var shortcuts: [DictationShortcut] { core.dictation.shortcuts }
    private var draft: DictationShortcut { DictationShortcut(trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines), expansion: expansion) }
    private var duplicate: Bool { shortcuts.enumerated().contains { $0.offset != editing && $0.element.trigger.caseInsensitiveCompare(draft.trigger) == .orderedSame } }
    private var canSave: Bool { draft.hasSpeakableTrigger && !draft.expansion.isEmpty && !duplicate && (editing != nil || shortcuts.count < DictationSettings.maxShortcuts) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            SettingsRow("Shortcuts", footnote: "Say a short phrase and the text you set is typed exactly as written, in place of the phrase.") {
                Text("\(shortcuts.count) of \(DictationSettings.maxShortcuts)").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            }
            if shortcuts.isEmpty {
                Text("No shortcuts yet. Add a phrase below, for example \"my email\".").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array(shortcuts.enumerated()), id: \.offset) { index, shortcut in
                HStack(alignment: .top, spacing: RickSpacing.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shortcut.trigger).font(.rickBody).lineLimit(2)
                        Text(shortcut.expansion).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(6)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Button("Edit") { (editing, trigger, expansion) = (index, shortcut.trigger, shortcut.expansion) }
                    Button("Remove") { remove(index) }
                }.rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
            }
            RickTextField("Phrase you say", text: $trigger, autocorrects: false)
            RickTextField("Text to type", text: $expansion.limited(to: DictationSettings.maxShortcutExpansion), lines: 1...6)
            if !trigger.isEmpty, !draft.hasSpeakableTrigger || duplicate {
                Text(duplicate ? "That phrase already has a shortcut." : "A phrase can use letters, numbers and spaces.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            }
            HStack {
                Button(editing == nil ? "Add shortcut" : "Save shortcut") { save() }.disabled(!canSave)
                if editing != nil { Button("Cancel") { reset() } }
            }
        }
    }

    private func save() {
        let entry = draft
        report.attempt { try core.setDictation { settings in
            if let editing, settings.shortcuts.indices.contains(editing) { settings.shortcuts[editing] = entry } else { settings.shortcuts.append(entry) }
        } }
        reset()
    }

    private func remove(_ index: Int) {
        report.attempt { try core.setDictation { if $0.shortcuts.indices.contains(index) { $0.shortcuts.remove(at: index) } } }
        reset()
    }

    private func reset() { (editing, trigger, expansion) = (nil, "", "") }
}

private extension Binding where Value == String {
    func limited(to count: Int) -> Binding<String> {
        Binding(get: { wrappedValue }, set: { wrappedValue = String($0.prefix(count)) })
    }
}

private struct VoiceSettingsView: View {
    @Bindable var core: RickCore
    let showPrivacy: () -> Void
    /// Unknown until the first read, which runs off the main thread, so no warning shows for a grant that has not been checked.
    @State private var grants: (accessibility: Bool, microphone: AVAuthorizationStatus)?
    @State private var words = ""
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report

    private var missingPermission: String? {
        guard let grants else { return nil }
        if core.dictation.enabled, !grants.accessibility { return String(localized: "Accessibility is off, so dictation cannot type into other apps.") }
        if core.voiceEnabled, !grants.accessibility { return String(localized: "Accessibility is off, so hold to talk works only while Rick is in front.") }
        switch grants.microphone {
        case .denied: return String(localized: "Microphone access is off for Rick.")
        case .restricted: return String(localized: "Microphone access is restricted on this Mac.")
        default: return nil
        }
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RickSpacing.lg) {
            if let missingPermission {
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: "\(missingPermission)", tone: .warning)
                    Spacer(minLength: 0)
                    Button("Privacy", action: showPrivacy)
                }.font(.rickCaption)
            }
            SettingsSection("Talk") {
                SettingsToggle("Push to talk",
                               footnote: "Turns on talking to Rick and hearing it back, including tap to talk, hands free and spoken replies. To talk, hold \(core.voiceKey.label) alone for a moment, speak, then let go to send. Esc cancels, and pressing any other key during the hold abandons it. Dictation runs on this Mac.",
                               isOn: Binding(get: { core.voiceEnabled }, set: { save(enabled: $0, key: core.voiceKey) }))
                SettingsRow("Key") {
                    SettingsMenu(selection: Binding(get: { core.voiceKey }, set: { save(enabled: core.voiceEnabled, key: $0) }),
                                 options: PushToTalkKey.allCases.filter { core.dictationKey.map($0.conflicts(with:)) != true }, title: \.label)
                }.disabled(!core.voiceEnabled)
            }
            SettingsSection("Dictation") {
                SettingsToggle("Dictate into any app",
                               footnote: core.dictationKey == nil
                                   ? "Off until you pick a Dictation key below. Then hold that key alone, speak, and let go to type what you said."
                                   : "Hold \(core.dictationKey?.label ?? "") alone, speak, then let go and the words are typed into the field you were in. Esc cancels. Ctrl+Option+Cmd+Z undoes the last dictation. It never types into password fields or sensitive apps, and the speech stays on this Mac.",
                               isOn: dictationOption(\.enabled))
                .disabled(core.dictationKey == nil)
                Group {
                    SettingsRow("Dictation key") {
                        SettingsMenu(selection: Binding(get: { core.dictationKey }, set: { key in report.attempt { try core.setDictation { $0.key = key?.rawValue ?? "" } } }),
                                     options: [nil] + PushToTalkKey.allCases.filter { !$0.conflicts(with: core.voiceKey) }.map(Optional.some), title: { $0?.label ?? String(localized: "None") })
                    }
                    SettingsToggle("Tidy with Apple's model",
                                   footnote: "Adds punctuation and removes filler words on this Mac, with no cloud. If it takes longer than about a second and a half, your words go in as spoken.",
                                   isOn: dictationOption(\.cleanup))
                    SettingsToggle("Use the app and window name", footnote: "Lets the tidy-up see the front app and window title to spell names. Never used in sensitive apps.", isOn: dictationOption(\.screenAware))
                        .disabled(!core.dictation.cleanup)
                    SettingsToggle("Spoken punctuation",
                                   footnote: "Say comma, period, question mark or new line and the symbol is typed. Spacing and capitals are fitted to where the cursor is.",
                                   isOn: dictationOption(\.spokenPunctuation))
                    DictationShortcutsEditor(core: core)
                    SettingsRow("My words", footnote: "One name or term per line, spelled the way you want it. Close sound-alikes in dictation become these.") {
                        Button("Save words") { report.attempt { try core.setDictation { $0.dictionary = Self.words(in: words) } } }
                            .disabled(Self.words(in: words) == core.dictation.dictionary)
                    }
                    TextEditor(text: $words).font(.rickBody).frame(height: RickSize.editor)
                        .scrollContentBackground(.hidden).rickCard(padding: RickSpacing.sm, radius: RickRadius.control)
                    ForEach(core.dictationSuggestions, id: \.self) { word in
                        SettingsRow("Add \"\(word)\"?", footnote: "You changed this after dictating.") {
                            Button("Add") { add(word) }
                            Button("Dismiss") { core.dictationSuggestions.removeAll { $0 == word } }
                        }
                    }
                }.disabled(!core.dictation.enabled)
            }
            SettingsSection("Speaking") {
                voiceInstall
                Group {
                    SettingsToggle("Say progress on long tasks", isOn: option(\.spokenProgress))
                    SettingsToggle("Say when background tasks finish", isOn: option(\.speakTaskResults))
                    SettingsToggle("Cursor companion", footnote: "A small companion follows your cursor while Rick listens and works.", isOn: option(\.cursorCompanion))
                    SettingsToggle("Speak suggestions", footnote: "Rick reads aloud a suggestion it shows on its own.", isOn: option(\.speakProactive))
                }.disabled(!core.voiceEnabled)
            }
            SettingsDisclosure("Hands free (Advanced)") {
                SettingsSection {
                    if !core.voiceEnabled { Text("Turn on Push to talk above to use hands free.").settingsFootnote() }
                    Group {
                        SettingsToggle("Tap to talk",
                                       footnote: "Tap \(core.voiceKey.label) once to listen without holding it. Rick sends when you pause, and another tap sends early. Tapping while Rick speaks cuts it off. Esc cancels.",
                                       isOn: option(\.handsFreeEnabled))
                        SettingsToggle("Speak over Rick",
                                       footnote: "Start talking while Rick speaks and it stops and listens. Rick's own voice is cancelled out of the microphone where this Mac supports it. Otherwise a loud room or loud speakers can fool it, so keep the volume moderate.",
                                       isOn: ambientOption(\.bargeInEnabled))
                        if let line = listenerStatus { StatusLabel(text: "\(line.text)", tone: line.tone, symbol: line.symbol).accessibilityElement(children: .combine) }
                        SettingsRow("Pause before sending", footnote: "How long you stay silent before Rick sends what you said.") {
                            RickStepper(label: "Pause before sending", value: option(\.endpointMs), range: 500...2000, step: 50, format: { String(localized: "\($0) ms", comment: "Milliseconds") })
                        }
                        SettingsRow("Listen for", footnote: "How long a follow-up may take to start.") {
                            RickStepper(label: "Listen for", value: option(\.conversationWindowSeconds), range: 3...15, format: { String(localized: "\($0) s", comment: "Seconds, abbreviated") })
                        }
                    }.disabled(!core.voiceEnabled)
                }
            }
        }
        .onAppear { words = core.dictation.dictionary.joined(separator: "\n") }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await readGrants()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    /// Accessibility comes from the permission cache, which probes the Dock on its own schedule and never on the main actor's time; the microphone is read off the main actor.
    private func readGrants() async {
        let microphone = await Task.detached { AVCaptureDevice.authorizationStatus(for: .audio) }.value
        grants = (ComputerPermissions.cached.accessibility, microphone)
    }

    @ViewBuilder private var voiceInstall: some View {
        let model = core.voiceModel
        let size = NeuralVoiceModel.downloadBytes.formatted(.byteCount(style: .file))
        switch model.state {
        case .installed:
            HStack(spacing: RickSpacing.sm) {
                StatusLabel(text: "Rick's voice is installed and runs on this Mac.", tone: .success)
                Spacer(minLength: 0)
                if !core.voiceEnabled { Button("Remove voice") { model.remove() } }
            }.font(.rickCaption)
        case .downloading(let fraction):
            HStack(spacing: RickSpacing.sm) {
                ProgressView(value: fraction)
                Button("Cancel") { model.cancel() }
            }
        case .missing:
            if core.voiceEnabled {
                HStack(spacing: RickSpacing.sm) {
                    StatusLabel(text: "Rick's voice is not installed, so replies show as text.", tone: .warning)
                    Spacer(minLength: 0)
                    Button("Install") { model.download() }
                }.font(.rickCaption)
            } else {
                Text("Rick speaks with its own voice, a \(size) download from huggingface.co that installs once when Push to talk is on.").settingsFootnote()
            }
        case .failed(let message):
            HStack(spacing: RickSpacing.sm) {
                StatusLabel(text: "\(message)", tone: .error)
                Spacer(minLength: 0)
                Button("Retry") { model.download() }
            }.font(.rickCaption)
        }
    }

    private func dictationOption(_ path: WritableKeyPath<DictationSettings, Bool>) -> Binding<Bool> {
        Binding(get: { core.dictation[keyPath: path] }, set: { value in report.attempt { try core.setDictation { $0[keyPath: path] = value } } })
    }

    private static func words(in text: String) -> [String] {
        Array(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(DictationSettings.maxDictionaryWords))
    }

    private func add(_ word: String) {
        report.attempt { try core.setDictation { if !$0.dictionary.contains(word) { $0.dictionary.append(word) } } }
        core.dictationSuggestions.removeAll { $0 == word }
        words = core.dictation.dictionary.joined(separator: "\n")
    }

    private func option<Value>(_ path: WritableKeyPath<RickSettings, Value>) -> Binding<Value> {
        Binding(get: { core.settingsFile.value[keyPath: path] }, set: { value in
            report.attempt { try core.setVoiceOption { $0[keyPath: path] = value } }
        })
    }

    /// A switch for speaking over Rick. Turning it on asks for the microphone when it has not been asked about yet.
    private func ambientOption(_ path: WritableKeyPath<RickSettings, Bool>) -> Binding<Bool> {
        Binding(get: { core.settingsFile.value[keyPath: path] }, set: { on in
            report.attempt { try core.setVoiceOption { $0[keyPath: path] = on } }
            guard on, grants?.microphone == .notDetermined else { return }
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                await readGrants()
            }
        })
    }

    /// What the always-on microphone is doing, or nil when Speak over Rick is off.
    private var listenerStatus: (text: String, tone: SettingsTone, symbol: String?)? {
        guard core.settingsFile.value.bargeInEnabled, let ambient = core.ambient else { return nil }
        switch ambient.status {
        case .off: return nil
        case .listening:
            let line = String(localized: "Listening for you while Rick speaks.")
            let mode = ambient.bargeInMode.map { $0 == .cancelling ? String(localized: "Echo cancellation on.") : String(localized: "Basic barge-in.") }
            return ([line, mode].compactMap { $0 }.joined(separator: " "), .success, "mic.fill")
        case .paused(let reason): return (reason, .neutral, "pause.circle")
        case .unavailable(let reason): return (reason, .warning, nil)
        }
    }

    private func save(enabled: Bool, key: PushToTalkKey) {
        report.attempt { try core.setVoice(enabled: enabled, key: key) }
    }
}

/// The pure choices behind the Brain pane.
enum ModelsPane {
    enum Source: CaseIterable {
        case thisMac, appleCloud, yourKey, anyProvider

        var title: String {
            switch self {
            case .thisMac: String(localized: "This Mac")
            case .appleCloud: String(localized: "Apple Cloud")
            case .yourKey: String(localized: "Your key")
            case .anyProvider: String(localized: "Any connected provider")
            }
        }

        /// What the first chain line shows. `anyProvider` is set from the command line or settings.json, so it is offered only while it is the choice.
        init(_ entry: ChainEntry?) {
            switch entry?.route ?? .local {
            case .local: self = .thisMac
            case .auto: self = .anyProvider
            case .pcc: self = .appleCloud
            case .cloud: self = .yourKey
            }
        }

        static let pickable: [Source] = [.thisMac, .appleCloud, .yourKey]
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
        case .anyProvider: .auto
        }
    }

    /// The route a pick switches to now, or nil while it is not usable: Apple Cloud needs its consent, and a provider needs to be connected.
    static func usableRoute(_ source: Source, provider: CloudProvider, connected: Bool, privateCloud: Bool) -> RoutePreference? {
        let usable = switch source {
        case .thisMac: true
        case .appleCloud: privateCloud
        case .yourKey: connected
        case .anyProvider: true
        }
        return usable ? route(source, provider: provider) : nil
    }

    /// The chain with its first line replaced; a later line that repeats it is dropped.
    static func chain(primary entry: ChainEntry, in chain: [ChainEntry]) -> [ChainEntry] { deduped([entry] + chain.dropFirst()) }

    /// Lines that repeat an earlier one are dropped. O(N).
    static func deduped(_ chain: [ChainEntry]) -> [ChainEntry] {
        var seen = Set<ChainEntry>()
        return chain.filter { seen.insert($0).inserted }
    }

    /// Moves a fallback line one place; the first line stays where it is.
    static func moved(_ chain: [ChainEntry], at index: Int, by step: Int) -> [ChainEntry] {
        let target = index + step
        guard index >= 1, index < chain.count, target >= 1, target < chain.count else { return chain }
        var next = chain
        next.swapAt(index, target)
        return next
    }

    /// Drops a fallback line; the first line stays.
    static func removed(_ chain: [ChainEntry], at index: Int) -> [ChainEntry] {
        guard index >= 1, index < chain.count else { return chain }
        var next = chain
        next.remove(at: index)
        return next
    }

    static func added(_ entry: ChainEntry, to chain: [ChainEntry]) -> [ChainEntry] { deduped(chain + [entry]) }

    /// A model that is the provider's chosen one is not stored on the line, so the line follows the provider's pick.
    static func override(_ model: String, default chosen: String) -> String? { model.isEmpty || model == chosen ? nil : model }

    /// What Add offers: each connected provider, This Mac, Apple Cloud once it is allowed, then any connected provider, minus what the chain already has.
    static func additions(connected: [CloudProvider], privateCloud: Bool, to chain: [ChainEntry]) -> [ChainEntry] {
        let all = connected.map { ChainEntry(route: .cloud($0)) } + [ChainEntry(route: .local)] + (privateCloud ? [ChainEntry(route: .pcc)] : []) + [ChainEntry(route: .auto)]
        let have = Set(chain)
        return all.filter { !have.contains($0) }
    }

    /// A provider that can no longer answer leaves the chain, and a first line that was it becomes This Mac.
    static func chain(without route: RoutePreference, from chain: [ChainEntry]) -> [ChainEntry] {
        let kept = chain.filter { $0.route != route }
        return chain.first?.route == route ? deduped([ChainEntry(route: .local)] + kept) : kept
    }

    /// The provider Your key shows: the last one picked here, else the routed one, else the first that is connected, else the first listed.
    static func keyProvider(route: RoutePreference, remembered: CloudProvider?, connected: [CloudProvider]) -> CloudProvider {
        if let remembered { return remembered }
        if case .cloud(let routed) = route { return routed }
        return connected.first ?? CloudProvider.allCases[0]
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
        case "auto": Source.anyProvider.title
        default: CloudProvider(rawValue: target).map(title) ?? target
        }
    }

    /// What the person should know about the Helpers choice right now: that it is not usable and the jobs follow the chat, or that the jobs that read images follow the chat.
    static func helperNotes(_ choice: HelperChoice, usable: Bool, readsImages: Bool) -> [String] {
        guard choice != .same else { return [] }
        guard usable else { return [String(localized: "\(title(helper: helperTarget(choice))) is not available, so side jobs follow the chat.")] }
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

private struct BrainSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var remembered: CloudProvider?
    @State private var chosen: ModelsPane.Source?

    private var primary: ChainEntry? { core.modelChain.first }
    private var source: ModelsPane.Source { chosen ?? .init(primary) }
    private var provider: CloudProvider {
        ModelsPane.keyProvider(route: primary?.route ?? .local, remembered: remembered, connected: CloudProvider.allCases.filter { core.isConnected($0) })
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Where Rick thinks") {
                RickSegmented(label: "Model source", options: source == .anyProvider ? ModelsPane.Source.allCases : ModelsPane.Source.pickable, selection: Binding(get: { source }, set: choose), title: \.title)
                switch source {
                case .thisMac: OnDeviceModelStatus(core: core)
                case .appleCloud: appleCloud
                case .yourKey: yourKey
                case .anyProvider: Text("Rick tries each connected provider in turn.").settingsFootnote(.rickTextSecondary)
                }
            }
            if source == .yourKey, core.isConnected(provider) { ModelChoiceView(core: core, provider: provider).id(provider) }
            FallbackSettingsView(core: core)
            let showsSideJobs = source != .thisMac || core.allowsPrivateCloud || CloudProvider.allCases.contains(where: core.isConnected)
            if showsSideJobs { HelperSettingsView(core: core) }
            CrewSettingsView(core: core, showsSideJobs: showsSideJobs)
            SettingsDisclosure("Advanced") {
                ImageSettingsView(core: core)
            }
        }
        .onChange(of: primary) { chosen = nil }
    }

    private func choose(_ next: ModelsPane.Source) {
        if case .cloud(let current)? = primary?.route { remembered = remembered ?? current }
        chosen = next
        route(next, provider: provider)
    }

    private func pick(_ next: CloudProvider) {
        remembered = next
        route(.yourKey, provider: next)
    }

    private func route(_ source: ModelsPane.Source, provider: CloudProvider) {
        guard let target = ModelsPane.usableRoute(source, provider: provider, connected: core.isConnected(provider), privateCloud: core.allowsPrivateCloud) else { return }
        report.attempt { try core.setModelChain(ModelsPane.chain(primary: ChainEntry(route: target), in: core.modelChain)) }
    }

    private var appleCloud: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Apple’s own servers answer when you pick this, and also step in when a request is too large for this Mac or your provider fails.")
                .settingsFootnote(.rickTextSecondary)
            SettingsToggle("Use Apple Private Cloud", footnote: "\(ModelRouter.pccNote)",
                           isOn: Binding(get: { core.allowsPrivateCloud }, set: { value in
                               report.attempt {
                                   try core.setPrivateCloud(allowed: value)
                                   try core.setModelChain(value ? ModelsPane.chain(primary: ChainEntry(route: .pcc), in: core.modelChain) : ModelsPane.chain(without: .pcc, from: core.modelChain))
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
                        try core.setModelChain(ModelsPane.chain(without: .cloud(provider), from: core.modelChain))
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
                    ? Text("Connecting sends your messages, and anything Rick reads for a task, to \(destination). Summaries of long chats, skill reviews, screen reading and desktop tasks go there too when the chat or the Side jobs model points to it. Your key stays in your Keychain.")
                    : Text("Connecting sends your messages, and anything Rick reads for a task, to \(destination). Summaries of long chats, skill reviews, screen reading and desktop tasks go there too when the chat or the Side jobs model points to it."))
                    .settingsFootnote()
            }
        }
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            RickTextField("Server address", text: addressText, prompt: "http://localhost:11434/v1", autocorrects: false, onSubmit: connect)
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
            try core.setModelChain(ModelsPane.chain(primary: ChainEntry(route: .cloud(provider)), in: core.modelChain))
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
            RickTextField("Search, or type a model id", text: $search, autocorrects: false) {
                if let model = CloudModelPicker.submitted(found.recommended + found.others, typed: search) { choose(model.id) }
            }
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
            .rickScrollEdges()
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
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(selected ? Color.rickSurfaceActive : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(model.id).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HelperSettingsView: View {
    @Bindable var core: RickCore

    var body: some View {
        let choice = core.auxChoice(.fast)
        let usable = switch choice {
        case .same, .local: true
        case .pcc: core.allowsPrivateCloud
        case .cloud(let provider, _): core.isConnected(provider)
        }
        SettingsSection("Side jobs") {
            AuxSlotRows(core: core, slot: .fast, title: "Side jobs model", footnote: "Side jobs get summaries of long chats, without meeting details, and live screenshots for screen reading and desktop tasks. Same as chat sends them wherever the chat goes.", seesImagesOnly: false)
            ForEach(ModelsPane.helperNotes(choice, usable: usable, readsImages: core.helperReadsImages()), id: \.self) { Text($0).settingsFootnote() }
            AuxSlotRows(core: core, slot: .vision, title: "Vision", footnote: "Reads screens and pictures. Only models that read images are listed.", seesImagesOnly: true)
            AuxSlotRows(core: core, slot: .voice, title: "Voice", footnote: "Answers spoken turns. A quick model gives a quicker first word.", seesImagesOnly: false)
        }
    }
}

/// One side-job slot: where it runs, and which model when that is a provider.
private struct AuxSlotRows: View {
    @Bindable var core: RickCore
    let slot: AuxSlot
    let title: LocalizedStringKey
    let footnote: LocalizedStringKey
    /// Offers only providers whose chosen model reads images.
    let seesImagesOnly: Bool
    @Environment(\.settingsReport) private var report
    @State private var listed: [ListedModel] = []

    var body: some View {
        let choice = core.auxChoice(slot)
        let target = ModelsPane.helperTarget(choice)
        let connected = CloudProvider.allCases.filter { core.isConnected($0) && (!seesImagesOnly || core.seesImages($0)) }
        SettingsRow(title, footnote: footnote) {
            SettingsMenu(selection: Binding(get: { target }, set: { value in report.attempt { try core.setAux(slot, ModelsPane.helperChoice(target: value, model: CloudProvider(rawValue: value).map(core.cloudModel) ?? "")) } }),
                         options: ModelsPane.helperTargets(connected: connected, privateCloud: core.allowsPrivateCloud, current: target), title: { ModelsPane.title(helper: $0) })
        }
        .task(id: target) {
            listed = []
            guard let provider = CloudProvider(rawValue: target), core.isConnected(provider) else { return }
            let found = await core.listing(provider)
            if !Task.isCancelled { listed = found.models }
        }
        if case .cloud(let provider, let model) = choice {
            let found = CloudModelPicker.sections(provider, listed: listed, current: model, matching: "")
            SettingsRow("Model") {
                SettingsMenu(selection: Binding(get: { model }, set: { id in report.attempt { try core.setAux(slot, .cloud(provider, model: id)) } }),
                             options: (found.recommended + found.others).map(\.id), title: { ModelName($0).title })
            }
        }
    }
}

/// The ordered fallback lines after the first: where Rick tries next when the first cannot answer.
private struct FallbackSettingsView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        let chain = core.modelChain
        let adds = ModelsPane.additions(connected: CloudProvider.allCases.filter(core.isConnected), privateCloud: core.allowsPrivateCloud, to: chain)
        SettingsSection("If it fails") {
            if chain.count < 2 { Text("Nothing yet. If the first choice fails, Rick says so.").settingsFootnote() }
            ForEach(Array(chain.enumerated().dropFirst()), id: \.element) { index, entry in
                FallbackRow(core: core, entry: entry, canMoveUp: index > 1, canMoveDown: index < chain.count - 1,
                            move: { step in save(ModelsPane.moved(chain, at: index, by: step)) },
                            remove: { save(ModelsPane.removed(chain, at: index)) },
                            setModel: { model in var next = chain; next[index].model = model; save(next) })
            }
            if !adds.isEmpty {
                Menu("Add") {
                    ForEach(adds, id: \.self) { added in Button(ModelsPane.title(helper: added.route.setting)) { save(ModelsPane.added(added, to: chain)) } }
                }
                .menuStyle(.button).fixedSize()
            }
            Text("Rick never switches silently. It says which model answered. Offline, it uses this Mac.").settingsFootnote()
        }
    }

    private func save(_ chain: [ChainEntry]) { report.attempt { try core.setModelChain(ModelsPane.deduped(chain)) } }
}

private struct FallbackRow: View {
    @Bindable var core: RickCore
    let entry: ChainEntry
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void
    let remove: () -> Void
    let setModel: (String?) -> Void
    @State private var listed: [ListedModel] = []

    var body: some View {
        let name = ModelsPane.title(helper: entry.route.setting)
        HStack(spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(name).font(.rickRow).lineLimit(1).truncationMode(.tail).help(name)
                if case .cloud(let provider) = entry.route {
                    let chosen = core.cloudModel(for: provider)
                    let current = entry.model ?? chosen
                    let found = CloudModelPicker.sections(provider, listed: listed, current: current, matching: "")
                    SettingsMenu(selection: Binding(get: { current }, set: { setModel(ModelsPane.override($0, default: chosen)) }),
                                 options: (found.recommended + found.others).map(\.id), title: { ModelName($0).title })
                        .task(id: core.isConnected(provider)) {
                            guard core.isConnected(provider) else { return }
                            let found = await core.listing(provider)
                            if !Task.isCancelled { listed = found.models }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { move(-1) } label: { Image(systemName: "chevron.up") }.disabled(!canMoveUp).accessibilityLabel("Move \(name) up")
            Button { move(1) } label: { Image(systemName: "chevron.down") }.disabled(!canMoveDown).accessibilityLabel("Move \(name) down")
            Button(role: .destructive, action: remove) { Image(systemName: "xmark") }.accessibilityLabel("Remove \(name)")
        }
        .buttonStyle(.borderless)
    }
}

/// How many things Rick runs at once, and where each kind of crew helper thinks.
private struct CrewSettingsView: View {
    @Bindable var core: RickCore
    /// Whether the Side jobs section is on screen for helpers to point at.
    let showsSideJobs: Bool
    @Environment(\.settingsReport) private var report
    @State private var agents = AgentProfiles.current
    @State private var removing: AgentProfile?

    /// `helpers` follows the Helpers choice; the rest are the Helpers menu's own targets.
    private static let followsHelpers = "helpers"

    var body: some View {
        let connected = CloudProvider.allCases.filter(core.isConnected)
        SettingsSection("Helpers working together") {
            SettingsRow("Working at once", footnote: "Background tasks, routine runs and crew helpers share this limit. The rest wait for a free slot.") {
                RickStepper(label: "Working at once", value: Binding(get: { core.fanOutLimit }, set: { value in report.attempt { try core.setFanOutLimit(value) } }), range: 1...8)
            }
            SettingsRow("Long job limit", footnote: "How long a long job may run in all when its start names no time. It stops there, with its notes kept.") {
                RickStepper(label: "Long job limit", value: Binding(get: { core.longJobMinutes }, set: { value in report.attempt { try core.setLongJobMinutes(value) } }), range: 5...240, step: 5,
                            format: { String(localized: "\($0) min", comment: "Minutes, abbreviated") })
            }
            ForEach([WorkerRole.research, .mail]) { role in
                let own = core.ownCrewChoice(for: role.id)
                let target = own.map(ModelsPane.helperTarget) ?? Self.followsHelpers
                SettingsRow("\(role.title) helper model") {
                    SettingsMenu(selection: Binding(get: { target }, set: { value in
                        report.attempt { try core.setCrewChoice(value == Self.followsHelpers ? nil : ModelsPane.helperChoice(target: value, model: CloudProvider(rawValue: value).map(core.cloudModel) ?? ""), for: role.id) }
                    }), options: [Self.followsHelpers] + ModelsPane.helperTargets(connected: connected, privateCloud: core.allowsPrivateCloud, current: target == Self.followsHelpers ? "same" : target),
                                 title: { $0 == Self.followsHelpers ? showsSideJobs ? String(localized: "Same as Side jobs model") : String(localized: "Same as chat") : ModelsPane.title(helper: $0) })
                }
            }
            Text(showsSideJobs ? "The Mac helper follows the Side jobs model, and the coder helper uses its own agent’s model." : "The Mac helper follows the chat model, and the coder helper uses its own agent’s model.").settingsFootnote()
        }
        SettingsSection("Agents") {
            if agents.isEmpty { Text("No agents yet. Ask Rick to create one.").settingsFootnote() }
            ForEach(agents) { agent in
                HStack(alignment: .top, spacing: RickSpacing.md) {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(agent.name).font(.rickRow).lineLimit(1).truncationMode(.tail)
                        Text(WorkerRole(id: agent.baseRoleID)?.title ?? agent.baseRoleID).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Button("Remove", role: .destructive) { removing = agent }.accessibilityLabel("Remove \(agent.name)")
                }
            }
        }
        .task {
            agents = AgentProfiles.current
            for await _ in NotificationCenter.default.notifications(named: .rickAgentsChanged) { agents = AgentProfiles.current }
        }
        .heldConfirmationDialog("Remove this agent?", item: $removing) { agent in
            Button("Remove", role: .destructive) {
                report.attempt {
                    guard let file = AgentProfiles.shared else { return }
                    try AgentProfiles.update(file) { try _ = AgentProfiles.remove(&$0, agent.id) }
                    agents = AgentProfiles.current
                }
            }
        } message: { agent in Text("\(agent.name) leaves the list. Its chat thread, folder and memories stay on disk.") }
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
        SettingsSection("Images") {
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

func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}
