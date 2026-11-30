import AppKit
import RHome
import RTools
import SwiftUI

enum OnboardingStep: Int, CaseIterable {
    case welcome, brain, tryIt, context, access, voice, meetings, system

    var title: String {
        switch self {
        case .welcome: String(localized: "Meet Rick")
        case .brain: String(localized: "Choose where Rick thinks")
        case .context: String(localized: "Share what you are looking at with Rick?")
        case .access: String(localized: "Allow what you want")
        case .meetings: String(localized: "Let Rick record your meetings?")
        case .voice: String(localized: "Talk to Rick")
        case .system: String(localized: "Fit Rick into your Mac")
        case .tryIt: String(localized: "Try it")
        }
    }

    var summary: String {
        switch self {
        case .welcome: String(localized: "Rick is an assistant that lives at the top of your screen and does things on your Mac when you ask.")
        case .brain: String(localized: "Pick the one model Rick uses, then test that it answers. Rick never picks one for you or switches on its own. You can change it any time in Settings.")
        case .context: String(localized: "With this on, your messages carry what is in front of you, so you can say “this” and Rick knows what you mean. Nothing is shared until you choose Allow.")
        case .access: String(localized: "Rick works without these. Each one unlocks something, and you can change them later in Settings.")
        case .meetings: String(localized: "When a call starts, Rick can offer to record it and write a transcript, a summary and action items.")
        case .voice: String(localized: "Hold a key and speak. Rick listens on this Mac and can answer out loud.")
        case .system: String(localized: "Each is optional. Nothing changes until you say yes, and you can undo it later in Settings.")
        case .tryIt: String(localized: "Send one message to see Rick work.")
        }
    }
}

/// First-run setup, shown inside the open notch: what Rick is, where it thinks, what it may use, and one real message. The step lives with the panel so closing it mid-setup loses nothing.
struct OnboardingView: View {
    let core: RickCore
    let chat: ChatStore
    @Binding var step: OnboardingStep
    let finish: () -> Void
    @State private var report = SettingsReport()
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        VStack(spacing: 0) {
            progress
            ScrollView {
                page.id(step).transition(.opacity)
                    .frame(maxWidth: NotchMetrics.readingWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(RickSpacing.xl)
            }
            .scrollPosition($scroll)
            .scrollBounceBehavior(.basedOnSize)
            .rickScrollEdges()
            SettingsBanner(report: report).padding(.horizontal, RickSpacing.xl).padding(.bottom, RickSpacing.sm)
            Divider()
            footer
        }
        .font(.rickBody)
        .foregroundStyle(Color.rickTextPrimary)
        .buttonStyle(.rick())
        .toggleStyle(RickToggleStyle())
        .disclosureGroupStyle(RickDisclosureStyle())
        .environment(\.settingsReport, report)
        .rickAnimation(.morph, value: step)
        .onChange(of: step) { _, now in
            OnboardingProgress.save(now)
            scroll.scrollTo(edge: .top)
        }
    }

    private var progress: some View {
        HStack(spacing: RickSpacing.xs) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                let capsule = Capsule().fill(item.rawValue <= step.rawValue ? Color.rickAccent : Color.rickStroke).frame(height: RickSpacing.xxs)
                if item.rawValue < step.rawValue {
                    Button { step = item } label: { capsule.padding(.vertical, RickSpacing.xs).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Go back to step \(item.rawValue + 1): \(item.title)")
                } else {
                    capsule.padding(.vertical, RickSpacing.xs)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Step \(item.rawValue + 1) of \(OnboardingStep.allCases.count): \(item.title)")
                        .accessibilityAddTraits(item == step ? .isSelected : [])
                }
            }
        }
        .padding([.horizontal, .top], RickSpacing.xl)
        .accessibilityElement(children: .contain)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if step == .welcome {
                RickMarkDrawing(paused: hidden, frameInterval: RickMotion.Mark.idleFrameInterval, idleBreathing: Self.welcomeBreaths * RickMotion.Mark.breathPeriod)
                    .frame(width: markSide, height: markSide).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(step.title).font(.rickGreeting).accessibilityAddTraits(.isHeader)
                Text(step.summary).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            }
            switch step {
            case .welcome: WelcomeStep(core: core)
            case .brain: BrainStep(core: core)
            case .tryIt: TryStep(core: core, chat: chat)
            case .context: ContextStep(core: core)
            case .access: SystemAccessSection(items: [.calendar, .reminders, .contacts, .systemAudio, .inputMonitoring], includesSpeedUp: true, forSetup: true)
            case .voice: VoiceStep(core: core)
            case .meetings: MeetingsStep()
            case .system: StartupQuestions(core: core)
            }
        }
    }

    @ScaledMetric(relativeTo: .largeTitle) private var markSide = RickSize.pillMark * 2
    @Environment(\.rickContentHidden) private var hidden
    private static let welcomeBreaths = 5.0

    /// One row while it fits; long translations or large text stack it, so no button is ever cut off.
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) {
                back
                Spacer(minLength: 0)
                forward
            }
            VStack(alignment: .trailing, spacing: RickSpacing.sm) {
                HStack(spacing: RickSpacing.sm) { forward }
                back.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(RickSpacing.lg)
    }

    @ViewBuilder private var back: some View {
        if step != .welcome { Button("Back") { move(by: -1) } }
    }

    /// Context and meetings have no Continue: their own two buttons are the only ways on, so Return never answers for the person.
    @ViewBuilder private var forward: some View {
        switch step {
        case .context:
            Button("Not now") { answerContext(false) }.accessibilityHint("Messages carry nothing from your screen.")
            Button("Allow") { answerContext(true) }.buttonStyle(.rick(.primary)).accessibilityHint("Messages carry what you are looking at, as listed above.")
        case .meetings:
            Button("Not now") { move(by: 1) }
            Button("Turn on", action: turnOnMeetings).buttonStyle(.rick(.primary))
        case .system:
            Button("Done", action: finish).buttonStyle(.rick(.primary)).keyboardShortcut(.defaultAction)
        default:
            Button("Continue") { move(by: 1) }
                .buttonStyle(.rick(.primary)).keyboardShortcut(.defaultAction)
                .disabled(step == .brain && core.modelCheck != .passed)
        }
    }

    private func move(by delta: Int) {
        if let next = OnboardingStep(rawValue: step.rawValue + delta) { step = next }
    }

    private func answerContext(_ on: Bool) {
        report.attempt { try core.setFrontContext(on) }
        if report.message == nil { move(by: 1) }
    }

    /// The microphone is asked in the voice step; it is asked here only if that was skipped.
    private func turnOnMeetings() {
        report.attempt { try core.setMeetingsEnabled(true) }
        guard report.message == nil else { return }
        if SystemAccess.microphone.status == .notAsked { Task { await SystemAccess.microphone.request() } }
        move(by: 1)
    }
}

struct OnboardingFact: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: RickSpacing.md) {
            Image(systemName: symbol).font(.rickTabGlyph).foregroundStyle(Color.rickAccent).frame(width: RickSize.notchTab.width).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(title).font(.rickRow)
                Text(detail).settingsFootnote(.rickTextSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct WelcomeStep: View {
    let core: RickCore

    var body: some View {
        SettingsSection("Where Rick lives") {
            OnboardingFact(symbol: "cursorarrow.click", title: "The notch",
                           detail: "Hover over the notch at the top of your screen, or click it, to open Rick. A Mac without a notch gets a small one at the top center.")
            OnboardingFact(symbol: "menubar.rectangle", title: "The menu bar", detail: "Click the Rick icon in the menu bar and choose Open Rick.")
            OnboardingFact(symbol: "mic", title: "Your voice", detail: "Hold \(core.voiceKey.label) and ask something. Rick can answer out loud once its voice is installed.")
        }
        SettingsRow("Your data", footnote: "Rick has no account and no server that reads your data. What you ask goes to the model provider you choose, with your own key.") {
            Button("What leaves your Mac") { RickDocument.privacy.show() }
        }
    }
}

private struct VoiceStep: View {
    let core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        SettingsSection("Hold to talk") {
            OnboardingFact(symbol: "mic", title: "Hold \(core.voiceKey.label) and ask something",
                           detail: "Let go to send. Esc cancels. You can also click the mic in the composer, then click Stop or simply pause to send.")
            SettingsRow("Talk key") {
                SettingsMenu(selection: Binding(get: { core.voiceKey }, set: { key in report.attempt { try core.setVoice(enabled: core.voiceEnabled, key: key) } }),
                             options: PushToTalkKey.allCases, title: \.label)
            }
            .disabled(!core.voiceEnabled)
            OnboardingFact(symbol: "waveform", title: "Say \u{201C}\(WakePhrase.text)\u{201D} to open the notch",
                           detail: "Said on its own, it opens the notch the way hovering does, ready for you to type. It listens on this Mac only and never sends what it hears. While it is on, macOS shows the orange microphone indicator.")
            SettingsToggle("Listen for \u{201C}\(WakePhrase.text)\u{201D}",
                           isOn: Binding(get: { core.settingsFile.value.wakeWord }, set: { on in report.attempt { try core.setVoiceOption { $0.wakeWord = on } } }))
                .disabled(!core.voiceEnabled)
        }
        SystemAccessSection(items: [.microphone, .computerUse])
        Text("Without Accessibility, part of Computer use, the key works only while Rick is in front.").settingsFootnote()
        SettingsSection("Rick's voice") {
            VoiceInstallRow(core: core)
            Text("Skip it and Rick installs the voice the first time you talk.").settingsFootnote()
        }
    }
}

/// Front-app context, asked once with nothing chosen for the person: exactly what a message carries, where it goes, and Allow or Not now, which sit in the footer.
private struct ContextStep: View {
    let core: RickCore

    private var destination: String {
        guard let model = core.selectedModel else { return String(localized: "It goes with your message to the model you choose, and to whichever model you switch to later.") }
        return model.leavesMac
            ? String(localized: "It goes with your message to \(model.name), the model you picked, and to whichever model you switch to later.")
            : String(localized: "Your model runs on this Mac, so it stays on this Mac. If you switch to a model off this Mac, it goes there with your message.")
    }

    var body: some View {
        SettingsSection("What a message carries") {
            OnboardingFact(symbol: "macwindow", title: "The app in front and its window title",
                           detail: "Password managers, banking apps and any app you add under Sensitive apps in Settings > Privacy share only their name.")
            OnboardingFact(symbol: "link", title: "The page address in a browser", detail: "Without the part after ? or #, which often holds sign-in codes.")
            OnboardingFact(symbol: "text.cursor", title: "Text you have selected", detail: "Up to 1,500 characters. Never from a password field.")
            OnboardingFact(symbol: "exclamationmark.bubble", title: "Dialogs open on screen", detail: "From any app, so Rick knows when one is waiting for you.")
            OnboardingFact(symbol: "photo", title: "A picture of the window", detail: "Only when a message seems to need the screen and your model reads images.")
        }
        SettingsSection("Where it goes") {
            Text(destination).settingsFootnote(.rickTextSecondary)
            Text("Your clipboard is never included. An eye beside Rick's status in the notch shows when a message carried this. Change it any time in Settings > Privacy.").settingsFootnote()
            Button("What leaves your Mac") { RickDocument.privacy.show() }.buttonStyle(.rick(.ghost, size: .compact)).foregroundStyle(Color.rickLink)
        }
    }
}

private struct MeetingsStep: View {
    var body: some View {
        SettingsSection("What to expect") {
            OnboardingFact(symbol: "hand.raised", title: "Asks every time", detail: "Rick never records a meeting without your yes.")
            OnboardingFact(symbol: "waveform", title: "Your mic and the call's sound", detail: "Rick needs Microphone access, which macOS asks for once. System Audio Recording is asked the first time a meeting records.")
            OnboardingFact(symbol: "lock", title: "Stays on this Mac", detail: "The audio and the transcript are kept only on this Mac.")
        }
    }
}

private struct BrainStep: View {
    let core: RickCore

    /// Picking a model in setup runs its test at once, since Continue waits for it; Settings leaves the test to its button.
    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            ModelSelectionView(core: core)
            if core.selectedModel != nil, core.modelCheck != .passed {
                Text("Continue opens once your model answers a short test. A failed test says why, such as a rejected key, no network or a rate limit.").settingsFootnote()
            }
        }
        .task(id: core.selectedModel) {
            if core.selectedModel != nil, core.modelCheck == .untested { await core.testModel() }
        }
    }
}

/// Every permission with its live status and the buttons to allow it, in setup and in Settings → Privacy. Polling only reads grants; asking happens only from a button.
/// `forSetup` keeps the page short: the optional grants and the app shortcuts wait behind a disclosure, and each app is allowed on its own.
struct SystemAccessSection: View {
    var title: LocalizedStringKey?
    var items = SystemAccess.allCases
    var includesSpeedUp = false
    var forSetup = false
    @State private var statuses: [SystemAccess: SystemAccess.Status] = [:]
    @State private var speedUpApps: [SpeedUpApp]?
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        let extras = forSetup ? items.filter(\.isOptional) : []
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection(forSetup && title == nil ? "Most useful" : title) {
                rows(forSetup ? items.filter { !$0.isOptional } : items)
                if includesSpeedUp, !forSetup { speedUp }
            }
            if forSetup, !extras.isEmpty || includesSpeedUp {
                SettingsDisclosure("Optional extras") {
                    SettingsSection {
                        rows(extras)
                        if includesSpeedUp { speedUp }
                    }
                }
            }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            if includesSpeedUp { await refreshApps() }
            while !Task.isCancelled {
                await refreshStatuses()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refresh() } }
    }

    private func rows(_ shown: [SystemAccess]) -> some View {
        ForEach(shown) { item in AccessRow(item: item, status: statuses[item], refresh: refresh) }
    }

    private var speedUp: some View { SpeedUpRow(apps: speedUpApps, bulk: !forSetup, refresh: refresh) }

    private func refresh() async {
        await refreshStatuses()
        if includesSpeedUp { await refreshApps() }
    }

    private func refreshStatuses() async {
        let now = await SystemAccess.current()
        if now != statuses { statuses = now }
    }

    private func refreshApps() async {
        let now = await SpeedUpApp.installed()
        if now != speedUpApps { speedUpApps = now }
    }
}

/// Setup floats above System Settings and cannot close itself, so it steps aside, and comes back on the same step once the person moves on to any other app. Links to a website step aside the same way.
@MainActor func openPane(_ url: URL, host: NotchViewModel?) {
    NSWorkspace.shared.open(url)
    guard let host, host.isOnboarding else { return }
    host.close()
    SetupReturn.watch(host, aside: NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier })
}

@MainActor private enum SetupReturn {
    static var observer: (any NSObjectProtocol)?

    /// `aside` is the app the link opens in, which comes to the front on its own and is not the person moving on.
    static func watch(_ host: NotchViewModel, aside: String?) {
        let center = NSWorkspace.shared.notificationCenter
        if let observer { center.removeObserver(observer) }
        observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                guard id != aside, let observer else { return }
                center.removeObserver(observer)
                Self.observer = nil
                if host.isOnboarding { host.open() }
            }
        }
    }
}

/// Optional. Rick already works with every app through computer use; these grants only unlock faster built-in shortcuts.
private struct SpeedUpRow: View {
    let apps: [SpeedUpApp]?
    /// Whether one button allows every app at once, which launches each unopened app in turn and raises a prompt for each. Setup leaves that to the person, app by app.
    let bulk: Bool
    let refresh: @MainActor () async -> Void
    @State private var turningOn = false
    @State private var someRefused = false
    @Environment(\.notchHost) private var host

    private var missing: [SpeedUpApp] { apps?.filter { !$0.granted } ?? [] }
    private var statusText: String {
        guard apps != nil else { return String(localized: "Checking") }
        return missing.isEmpty ? String(localized: "Allowed") : String(localized: "Not allowed yet")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Image(systemName: "bolt").foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
                Text("Speed up apps").font(.rickRow)
                Spacer(minLength: RickSpacing.sm)
                if let apps, !apps.isEmpty {
                    StatusLabel(text: "\(statusText)", tone: missing.isEmpty ? .success : .neutral)
                        .accessibilityElement(children: .combine).accessibilityLabel("Speed up apps: \(statusText)")
                }
            }
            Text("Optional. Rick already works with every app through computer use. This lets it use faster built-in shortcuts for apps like Mail, Safari and Music.").settingsFootnote()
            if let apps {
                if apps.isEmpty {
                    Text("None of the apps Rick has shortcuts for are installed on this Mac.").settingsFootnote()
                } else {
                    ForEach(apps) { app in
                        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                            Text(app.name).font(.rickFootnote)
                            Spacer(minLength: RickSpacing.sm)
                            StatusLabel(text: app.granted ? "Allowed" : "Not allowed yet", tone: app.granted ? .success : .neutral)
                                .accessibilityElement(children: .combine)
                            if !app.granted {
                                Button("Allow…") { turnOn([app]) }.disabled(turningOn).buttonStyle(.rick(.secondary, size: .compact))
                                    .accessibilityLabel("Allow Rick to control \(app.name)")
                            }
                        }
                    }
                    if !missing.isEmpty { buttons }
                }
            }
        }
        .contentTransition(.opacity).rickAnimation(RickMotion.micro, value: apps?.map(\.granted))
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("macOS shows one prompt per app. Rick cannot combine them.").settingsFootnote()
            if bulk || someRefused {
                HStack(spacing: RickSpacing.xs) {
                    if bulk { Button("Turn on for all") { turnOn(missing) }.disabled(turningOn) }
                    if someRefused {
                        Button("Open System Settings") { openPane(SystemAccess.automationSettings, host: host) }
                            .accessibilityLabel("Open Automation in System Settings")
                    }
                }
                .buttonStyle(.rick(.secondary, size: .compact))
            }
            if someRefused { Text("macOS did not allow every app. You can change them in System Settings under Privacy & Security > Automation.").settingsFootnote() }
        }
    }

    private func turnOn(_ targets: [SpeedUpApp]) {
        turningOn = true
        Task {
            var refused = false
            for app in targets {
                if !(await AutomationConsent.grant(app.bundleID)) { refused = true }
            }
            someRefused = refused
            await refresh()
            turningOn = false
        }
    }
}

private struct AccessRow: View {
    let item: SystemAccess
    let status: SystemAccess.Status?
    let refresh: @MainActor () async -> Void
    @Environment(\.notchHost) private var host
    @Environment(\.settingsReport) private var report

    private var statusText: String { status?.text ?? String(localized: "Checking") }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Image(systemName: item.symbol).foregroundStyle(Color.rickTextSecondary).accessibilityHidden(true)
                Text(item.title).font(.rickRow)
                Spacer(minLength: RickSpacing.sm)
                StatusLabel(text: "\(statusText)", tone: status?.tone ?? .neutral)
                    .accessibilityElement(children: .combine).accessibilityLabel("\(item.title): \(statusText)")
            }
            Text(item.reason).settingsFootnote()
            if let missing = status?.missingPart { Text(missing).settingsFootnote(.rickTextSecondary) }
            if let status, status != .allowed, status != .restricted { buttons(for: status) }
        }
        .contentTransition(.opacity).rickAnimation(RickMotion.micro, value: status)
    }

    private func buttons(for status: SystemAccess.Status) -> some View {
        HStack(spacing: RickSpacing.xs) {
            if item.canPrompt, status == .notAsked || status.missingPart != nil {
                Button("Allow…") { Task { await item.request(); await refresh() } }.accessibilityLabel("Allow \(item.title)")
            }
            if !item.canPrompt || status == .denied || item.promptShowsOnce {
                Button("Open System Settings") { openPane(item.settings, host: host) }.accessibilityLabel("Open \(item.title) in System Settings")
            }
            if status == .needsScreenRecording {
                Button("Restart Rick") { report.attempt { try SystemAccess.restartRick() } }
            }
        }
        .buttonStyle(.rick(.secondary, size: .compact))
    }
}

private extension SystemAccess.Status {
    var text: String {
        switch self {
        case .allowed: String(localized: "Allowed")
        case .notAsked: String(localized: "Not allowed yet")
        case .denied: String(localized: "Not allowed")
        case .restricted: String(localized: "Blocked by a policy on this Mac")
        case .unchecked: String(localized: "Checked when a meeting records")
        case .needsAccessibility: String(localized: "Needs Accessibility")
        case .needsScreenRecording: String(localized: "Needs Screen Recording")
        }
    }

    /// Which of Computer use's two grants is still off, and where to turn it on.
    var missingPart: String? {
        switch self {
        case .needsAccessibility: String(localized: "Screen Recording is on. Turn Rick on under Privacy & Security > Accessibility in System Settings.")
        case .needsScreenRecording: String(localized: "Accessibility is on. Turn Rick on under Privacy & Security > Screen & System Audio Recording in System Settings. If you just did, restart Rick so macOS applies it.")
        default: nil
        }
    }

    var tone: RickTone {
        switch self {
        case .allowed: .success
        case .notAsked, .unchecked, .needsAccessibility, .needsScreenRecording: .neutral
        case .denied, .restricted: .warning
        }
    }
}

extension RickCore {
    /// Setup asks this before the screen and calendar questions, so the first two work whatever is allowed; the others appear only once their access is on.
    var starterPrompts: [String] {
        let screen = settingsFile.value.frontContext ? [String(localized: "What am I looking at? Keep it short.")] : []
        let calendar = SystemAccess.calendar.status == .allowed ? [String(localized: "What is on my calendar today?")] : []
        let generic = [String(localized: "What can you help me with on this Mac? Keep it short."),
                       String(localized: "Tell me something surprising I probably do not know. Keep it short."),
                       String(localized: "Help me plan the next hour. Ask me one question first.")]
        return Array((generic.prefix(1) + screen + calendar + generic.dropFirst()).prefix(3))
    }
}

private struct TryStep: View {
    let core: RickCore
    let chat: ChatStore
    @State private var sentRun: Int?
    @State private var refusal: String?

    private enum Outcome {
        case ready, working
        case done(String)
        case failed(String)

        var isWorking: Bool { if case .working = self { true } else { false } }
        var isDone: Bool { if case .done = self { true } else { false } }
    }

    private var outcome: Outcome {
        guard let sentRun, chat.runID == sentRun else { return .ready }
        if chat.phase != .idle { return .working }
        if chat.endedCleanly, let reply = chat.latestAssistant { return .done(reply.text) }
        return .failed(chat.errorText ?? String(localized: "Rick stopped before it finished."))
    }

    var body: some View {
        let current = outcome
        SettingsSection("Pick a first message") {
            ForEach(core.starterPrompts, id: \.self) { prompt in
                Button { send(prompt) } label: {
                    Label { Text(verbatim: prompt) } icon: { Image(systemName: "paperplane") }
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(current.isWorking)
                .accessibilityLabel("Ask Rick: \(prompt)")
            }
            if let refusal { StatusLabel(text: "\(refusal)", tone: .warning) }
            result(current)
        }
        .onChange(of: current.isDone) { _, done in if done { AccessibilityNotification.Announcement(String(localized: "Rick answered.")).post() } }
    }

    @ViewBuilder private func result(_ outcome: Outcome) -> some View {
        switch outcome {
        case .ready: EmptyView()
        case .working:
            HStack(spacing: RickSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Rick is thinking…").settingsFootnote(.rickTextSecondary)
            }
        case .done(let text):
            StatusLabel(text: "It works. Rick answered.", tone: .success)
            ReplyMarkdown(text: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).rickCard(.tile)
        case .failed(let detail):
            StatusLabel(text: "Rick could not answer. You can try again.", tone: .error)
            Text(detail).settingsFootnote()
        }
    }

    private func send(_ prompt: String) {
        refusal = nil
        guard chat.sendWidgetPress(prompt) else {
            refusal = core.modelBlocker?.message ?? (core.keysPending ? String(localized: "Rick is still starting. Try again in a moment.") : String(localized: "Rick is busy with another message. Try again in a moment."))
            return
        }
        sentRun = chat.runID
    }
}
