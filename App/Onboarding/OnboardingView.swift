import AppKit
import RHome
import RTools
import SwiftUI

enum OnboardingStep: Int, CaseIterable {
    case welcome, brain, access, meetings, voice, tryIt

    var title: String {
        switch self {
        case .welcome: String(localized: "Meet Rick")
        case .brain: String(localized: "Choose where Rick thinks")
        case .access: String(localized: "Allow what you want")
        case .meetings: String(localized: "Let Rick record your meetings?")
        case .voice: String(localized: "Talk to Rick")
        case .tryIt: String(localized: "Try it")
        }
    }

    var summary: String {
        switch self {
        case .welcome: String(localized: "Rick is an assistant that lives at the top of your screen and does things on your Mac when you ask.")
        case .brain: String(localized: "Pick the one model Rick uses, then test that it answers. Rick never picks one for you or switches on its own. You can change it any time in Settings.")
        case .access: String(localized: "Rick works without these. Each one unlocks something, and you can change them later in Settings.")
        case .meetings: String(localized: "When a call starts, Rick can offer to record it and write a transcript, a summary and action items.")
        case .voice: String(localized: "Hold a key and speak. Rick listens on this Mac and answers out loud.")
        case .tryIt: String(localized: "Send one message to see Rick work.")
        }
    }

    /// The steps that change nothing unless the person acts, so setup can move past them.
    var isOptional: Bool { self == .brain || self == .access || self == .meetings || self == .voice }
}

/// First-run setup, shown inside the open notch: what Rick is, where it thinks, what it may use, and one real message. The step lives with the panel so closing it mid-setup loses nothing.
struct OnboardingView: View {
    let core: RickCore
    let chat: ChatStore
    @Binding var step: OnboardingStep
    let finish: () -> Void
    @State private var report = SettingsReport()

    var body: some View {
        VStack(spacing: 0) {
            progress
            ScrollView {
                VStack(alignment: .leading, spacing: RickSpacing.lg) {
                    SettingsBanner(report: report)
                    page.id(step).transition(.opacity)
                }
                .frame(maxWidth: NotchMetrics.readingWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(RickSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            footer
        }
        .font(.rickBody)
        .foregroundStyle(Color.rickTextPrimary)
        .buttonStyle(.rick())
        .environment(\.settingsReport, report)
        .rickAnimation(.morph, value: step)
    }

    private var progress: some View {
        HStack(spacing: RickSpacing.xs) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                Capsule().fill(item.rawValue <= step.rawValue ? Color.rickAccent : Color.rickStroke).frame(height: RickSpacing.xxs)
            }
        }
        .padding([.horizontal, .top], RickSpacing.xl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count): \(step.title)")
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if step == .welcome { RickMark().frame(width: markSide, height: markSide).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text(step.title).font(.rickGreeting).accessibilityAddTraits(.isHeader)
                Text(step.summary).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            }
            switch step {
            case .welcome: WelcomeStep(core: core)
            case .brain: BrainStep(core: core)
            case .access: SystemAccessSection(includesSpeedUp: true)
            case .meetings: MeetingsStep(core: core, next: { move(by: 1) })
            case .voice: VoiceStep(core: core)
            case .tryIt: TryStep(core: core, chat: chat)
            }
        }
    }

    @ScaledMetric(relativeTo: .largeTitle) private var markSide = RickSize.pillMark * 2

    private var footer: some View {
        HStack(spacing: RickSpacing.sm) {
            if step != .welcome { Button("Back") { move(by: -1) } }
            Spacer(minLength: 0)
            if step.isOptional {
                Button("Skip for now") { move(by: 1) }.buttonStyle(.rick(.ghost)).foregroundStyle(Color.rickLink)
            }
            Button(step == .tryIt ? "Done" : "Continue") { step == .tryIt ? finish() : move(by: 1) }
                .buttonStyle(.rick(.primary)).keyboardShortcut(.defaultAction)
                .disabled(step == .brain && core.modelCheck != .passed)
        }
        .padding(RickSpacing.lg)
    }

    private func move(by delta: Int) {
        if let next = OnboardingStep(rawValue: step.rawValue + delta) { step = next }
    }
}

private struct OnboardingFact: View {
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
            OnboardingFact(symbol: "mic", title: "Your voice", detail: "Hold \(core.voiceKey.label) and ask something. Rick answers out loud.")
        }
    }
}

private struct VoiceStep: View {
    let core: RickCore

    var body: some View {
        SettingsSection("Hold to talk") {
            OnboardingFact(symbol: "mic", title: "Hold \(core.voiceKey.label) and ask something",
                           detail: "Let go to send. Esc cancels. Holding is the only way to talk.")
        }
        SystemAccessSection(items: [.microphone, .computerUse])
        Text("Without Accessibility, part of Computer use, the key works only while Rick is in front.").settingsFootnote()
    }
}

private struct MeetingsStep: View {
    let core: RickCore
    let next: () -> Void
    @Environment(\.settingsReport) private var report

    var body: some View {
        SettingsSection("What to expect") {
            OnboardingFact(symbol: "hand.raised", title: "Asks every time", detail: "Rick never records a meeting without your yes.")
            OnboardingFact(symbol: "waveform", title: "Your mic and the call's sound", detail: "macOS asks for Microphone access now, and for System Audio Recording the first time a meeting records.")
            OnboardingFact(symbol: "lock", title: "Stays on this Mac", detail: "The audio and the transcript are kept only on this Mac.")
        }
        HStack(spacing: RickSpacing.sm) {
            Spacer(minLength: 0)
            Button("Later", action: next)
            Button("Turn on") {
                report.attempt { try core.setMeetingsEnabled(true) }
                guard report.message == nil else { return }
                Task { await SystemAccess.microphone.request() }
                next()
            }
            .buttonStyle(.rick(.primary))
        }
    }
}

private struct BrainStep: View {
    let core: RickCore

    var body: some View {
        ModelSelectionView(core: core)
    }
}

/// Every permission with its live status and the buttons to allow it, in setup and in Settings → Privacy. Polling only reads grants; asking happens only from a button.
struct SystemAccessSection: View {
    var title: LocalizedStringKey?
    var items = SystemAccess.allCases
    var includesSpeedUp = false
    @State private var statuses: [SystemAccess: SystemAccess.Status] = [:]
    @State private var speedUpApps: [SpeedUpApp]?
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        SettingsSection(title) {
            ForEach(items) { item in
                AccessRow(item: item, status: statuses[item], refresh: refresh)
            }
            if includesSpeedUp { SpeedUpRow(apps: speedUpApps, refresh: refresh) }
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refresh() } }
    }

    private func refresh() async {
        statuses = await SystemAccess.current()
        if includesSpeedUp { speedUpApps = await SpeedUpApp.installed() }
    }
}

/// Setup floats above System Settings and cannot close itself, so it steps aside; opening it again resumes the same step.
@MainActor private func openPane(_ url: URL, host: NotchViewModel?) {
    if host?.isOnboarding == true { host?.close() }
    NSWorkspace.shared.open(url)
}

/// Optional. Rick already works with every app through computer use; these grants only unlock faster built-in shortcuts.
private struct SpeedUpRow: View {
    let apps: [SpeedUpApp]?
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
                        }
                        .accessibilityElement(children: .combine)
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
            HStack(spacing: RickSpacing.xs) {
                Button("Turn on for all") { turnOn() }.disabled(turningOn)
                if someRefused {
                    Button("Open Settings") { openPane(SystemAccess.automationSettings, host: host) }
                        .accessibilityLabel("Open Automation in System Settings")
                }
            }
            .buttonStyle(.rick(.secondary, size: .compact))
            if someRefused { Text("macOS did not allow every app. You can change them in System Settings under Privacy & Security > Automation.").settingsFootnote() }
        }
    }

    private func turnOn() {
        turningOn = true
        Task {
            var refused = false
            for app in missing {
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
            if let status, status != .allowed, status != .restricted { buttons(for: status) }
        }
        .contentTransition(.opacity).rickAnimation(RickMotion.micro, value: status)
    }

    private func buttons(for status: SystemAccess.Status) -> some View {
        HStack(spacing: RickSpacing.xs) {
            if item.canPrompt, status == .notAsked {
                Button("Allow…") { Task { await item.request(); await refresh() } }.accessibilityLabel("Allow \(item.title)")
            }
            if !item.canPrompt || status == .denied || item.promptShowsOnce {
                Button("Open Settings") { openPane(item.settings, host: host) }.accessibilityLabel("Open \(item.title) in System Settings")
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
        }
    }

    var tone: SettingsTone {
        switch self {
        case .allowed: .success
        case .notAsked, .unchecked: .neutral
        case .denied, .restricted: .warning
        }
    }
}

private struct TryStep: View {
    let core: RickCore
    let chat: ChatStore
    @State private var sentRun: Int?
    @State private var refusal: String?

    private static var prompt: String { String(localized: "What can you help me with on this Mac? Keep it short.") }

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
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            SettingsSection("Your first message") {
                Button(action: send) { Label("“\(Self.prompt)”", systemImage: "paperplane").multilineTextAlignment(.leading) }
                    .buttonStyle(.rick(.primary)).disabled(current.isWorking)
                    .accessibilityLabel("Ask Rick: \(Self.prompt)")
                if let refusal { StatusLabel(text: "\(refusal)", tone: .warning) }
                result(current)
            }
            SettingsSection("Open Rick later") {
                Text("Hover over the notch or click it, or choose Open Rick from the Rick icon in the menu bar.").settingsFootnote(.rickTextSecondary)
            }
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

    private func send() {
        refusal = nil
        guard chat.sendWidgetPress(Self.prompt) else {
            refusal = core.modelBlocker?.message ?? (core.keysPending ? String(localized: "Rick is still starting. Try again in a moment.") : String(localized: "Rick is busy with another message. Try again in a moment."))
            return
        }
        sentRun = chat.runID
    }
}
