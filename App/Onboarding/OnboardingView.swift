import AppKit
import RHome
import RModels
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
        case .brain: String(localized: "Rick works best with a cloud model you choose. Add a provider and key, or stay on this Mac. You can change this any time in Settings.")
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
            case .access: SystemAccessSection()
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
                           detail: "Let go to send. A quick tap starts and stops listening without holding, and Rick keeps listening for your answer.")
        }
        SystemAccessSection(items: [.microphone, .accessibility])
        Text("Without Accessibility the key works only while Rick is in front.").settingsFootnote()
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
    @Environment(\.settingsReport) private var report
    @State private var source: ModelsPane.Source
    @State private var provider: CloudProvider

    init(core: RickCore) {
        self.core = core
        _source = State(initialValue: .yourKey)
        _provider = State(initialValue: ModelsPane.keyProvider(route: core.modelChain.first?.route ?? .local, remembered: nil, connected: CloudProvider.allCases.filter { core.isConnected($0) }))
    }

    var body: some View {
        SettingsSection("Where Rick thinks") {
            RickSegmented(label: "Model source", options: [ModelsPane.Source.yourKey, .thisMac], selection: Binding(get: { source }, set: choose),
                          title: { $0 == .yourKey ? String(localized: "Cloud model (recommended)") : String(localized: "This Mac only") })
            if source == .thisMac {
                StatusLabel(text: "Limited", tone: .warning)
                OnDeviceModelStatus(core: core)
                Text("A smaller model that is less capable on hard tasks. Private, and it works offline. Nothing leaves this Mac.").settingsFootnote()
            } else {
                SettingsRow("Provider") {
                    SettingsMenu(selection: Binding(get: { provider }, set: { provider = $0; choose(.yourKey) }), options: CloudProvider.allCases, title: { ModelsPane.title($0) })
                }
                KeySetupView(core: core, provider: provider).id(provider)
            }
            Text("This Mac still handles private side jobs, like memory suggestions. If you skip, Rick answers on this Mac until you add a provider.").settingsFootnote()
        }
        if source == .yourKey, core.isConnected(provider) { ModelChoiceView(core: core, provider: provider).id(provider) }
    }

    private func choose(_ next: ModelsPane.Source) {
        source = next
        guard let route = ModelsPane.usableRoute(next, provider: provider, connected: core.isConnected(provider), privateCloud: core.allowsPrivateCloud) else { return }
        report.attempt { try core.setModelChain([ChainEntry(route: route)]) }
    }
}

/// Every permission with its live status and the buttons to allow it, in setup and in Settings → Privacy.
struct SystemAccessSection: View {
    var title: LocalizedStringKey?
    var items = SystemAccess.allCases
    @State private var statuses: [SystemAccess: SystemAccess.Status] = [:]
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        SettingsSection(title) {
            ForEach(items) { item in
                AccessRow(item: item, status: statuses[item], refresh: refresh)
            }
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refresh() } }
    }

    private func refresh() async { statuses = await SystemAccess.current() }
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

    /// Setup floats above System Settings and cannot close itself, so it steps aside; opening it again resumes the same step.
    private func openSettings() {
        if host?.isOnboarding == true { host?.close() }
        NSWorkspace.shared.open(item.settings)
    }

    private func buttons(for status: SystemAccess.Status) -> some View {
        HStack(spacing: RickSpacing.xs) {
            if item.canPrompt, status == .notAsked {
                Button("Allow…") { Task { await item.request(); await refresh() } }.accessibilityLabel("Allow \(item.title)")
            }
            if !item.canPrompt || status == .denied || item.promptShowsOnce {
                Button("Open Settings") { openSettings() }.accessibilityLabel("Open \(item.title) in System Settings")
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
            refusal = core.canChat ? String(localized: "Rick is busy with another message. Try again in a moment.") : core.modelStatus.detail
            return
        }
        sentRun = chat.runID
    }
}
