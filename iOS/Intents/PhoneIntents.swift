import AppIntents
import RChat
import RCore
import RDesign
import RHome
import RPhone
import RStore
import SwiftUI

/// The request, trimmed and not empty.
private func checkedRequest(_ text: String) throws -> String {
    let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !request.isEmpty else { throw RickIntentError.emptyRequest }
    return request
}

/// The chat a request from Siri or a Shortcut goes into: the main chat, so Rick has the conversation so far, or a new one when there is none.
@MainActor private func requestThread(_ sessions: SessionManager) async throws -> String {
    if let main = await sessions.mainChat() { return main.id }
    do { return try await sessions.createSideChat(title: "", source: "phone") } catch { throw RickIntentError.failed(error.localizedDescription) }
}

struct AskRickIntent: LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Ask Rick"
    static let description = IntentDescription("Asks Rick a question or a quick request and shows the answer with buttons to carry on. Anything that needs your approval is declined, since nobody is watching.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    /// The longest a quick answer waits. Past it the turn is stopped, and the person is pointed to a task.
    static let answerWait = 90

    @Parameter(title: "Request", requestValueDialog: "What do you want to ask Rick?") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Ask Rick \(\.$text)") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog & ShowsSnippetIntent {
        let request = try checkedRequest(text)
        let services = try await RickRuntime.shared.services()
        let turns = services.turns
        let thread = try await requestThread(services.sessions)
        let limit = Self.answerWait
        let answered = try await performBackgroundTask { @concurrent in
            do { try await turns.send(text: request, attachments: [], in: thread) } catch PhoneTurnError.busy { throw RickIntentError.failed(String(localized: "Rick is answering another message.")) }
            try await Self.wait(turns: turns, approvals: services.approvals, limit: limit, progress: progress)
            return await services.sessions.recentMessages(inSegment: thread, limit: 2).last { $0.role == .assistant }
        } onCancel: { _ in
            Task { await turns.stop() }
        }
        guard let reply = answered, reply.status == .complete else { throw RickIntentError.failed(String(localized: "It had nothing to say.")) }
        let words = reply.reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { throw RickIntentError.failed(String(localized: "It had nothing to say.")) }
        return .result(value: words, dialog: "\(words)", snippetIntent: AnswerSnippetIntent(thread: thread, answer: words, replies: reply.quickReplies))
    }
}

extension AskRickIntent {
    /// Waits for the turn to end. The system wants progress to know the intent is alive, and Rick cannot say how far a turn is, so it counts the seconds spent against the wait.
    @MainActor fileprivate static func wait(turns: PhoneTurnService, approvals: PhoneApprovalQueue, limit: Int, progress: Progress) async throws {
        progress.totalUnitCount = Int64(limit)
        var waited = 0
        while turns.isRunning, waited < limit {
            try Task.checkCancellation()
            // Nobody is here to answer a request, and the phone's own tools wait for one.
            for approval in approvals.pending { approvals.answer(approval.id, .deny, holdMs: 0) }
            try await Task.sleep(for: .seconds(1))
            waited += 1
            progress.completedUnitCount = Int64(waited)
        }
        if turns.isRunning {
            await turns.stop()
            throw RickIntentError.timedOut
        }
    }
}

/// The answer Ask Rick shows: the words, Rick's suggested replies as buttons, and one to open the chat. It reads only what it was given, so redrawing it for dark mode does nothing to the chat.
struct AnswerSnippetIntent: SnippetIntent {
    static let title: LocalizedStringResource = "Rick's Answer"
    static let isDiscoverable = false

    @Parameter(title: "Chat") var thread: String
    @Parameter(title: "Answer") var answer: String
    @Parameter(title: "Replies") var replies: [String]

    init() {}

    init(thread: String, answer: String, replies: [String]) {
        self.thread = thread
        self.answer = answer
        self.replies = replies
    }

    func perform() async throws -> some IntentResult & ShowsSnippetView {
        .result(view: AnswerSnippetView(thread: thread, answer: answer, replies: Array(replies.prefix(RickTaskAttributes.maxReplies))))
    }
}

private struct AnswerSnippetView: View {
    let thread: String
    let answer: String
    let replies: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            Text(answer).font(.rickBody).lineLimit(12).fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { buttons }
                VStack(spacing: RickSpacing.xs) { buttons }
            }
        }
        .padding()
    }

    private var buttons: some View {
        Group {
            ForEach(Array(replies.enumerated()), id: \.offset) { _, reply in
                Button(intent: QuickReplyIntent(thread: thread, text: reply)) { Text(verbatim: reply).lineLimit(1).frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            }
            Button(intent: OpenChatByIDIntent(thread: thread)) { Label("Open", systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        }
    }
}

struct OpenChatByIDIntent: AppIntent {
    static let title: LocalizedStringResource = "Open a Chat"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Chat") var thread: String

    init() {}

    init(thread: String) { self.thread = thread }

    @MainActor func perform() async throws -> some IntentResult {
        RickRuntime.shared.open(.chat(thread))
        return .result()
    }
}

struct HandToMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Give Rick a Task"
    static let description = IntentDescription("Hands a task to your Mac and returns its ID. Your Mac reports back in Rick, and asks before anything risky.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Goal", requestValueDialog: "What should Rick do?") var goal: String

    static var parameterSummary: some ParameterSummary { Summary("Give Rick the task \(\.$goal)") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let brief = try checkedRequest(goal)
        let services = try await RickRuntime.shared.services()
        var macs: [MacPresenceView] = []
        for await snapshot in services.work.snapshots() { macs = snapshot.macs; break }
        guard !macs.isEmpty else { throw RickIntentError.noMac }
        let thread = try await requestThread(services.sessions)
        let id: TaskID
        do { id = try await services.work.request(goal: brief, doneWhen: nil, conversation: thread) } catch { throw RickIntentError.failed(error.localizedDescription) }
        // A Live Activity can only start with the app in front, so this shows one when the intent ran there.
        await TaskActivityCenter.refresh(services.work)
        return .result(value: id, dialog: "Handed to your Mac.")
    }
}

struct StopEverythingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Everything in Rick"
    static let description = IntentDescription("Stops Rick's reply and the tasks it is running on your Mac.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = try await RickRuntime.shared.services()
        await services.turns.stop()
        for approval in services.approvals.pending { services.approvals.answer(approval.id, .deny, holdMs: 0) }
        var live: [TaskID] = []
        for await snapshot in services.work.snapshots() {
            live = snapshot.tasks.filter { !$0.state.isTerminal && ($0.origin == "phone" || $0.origin == "routine") }.map(\.id)
            break
        }
        for task in live { await TaskActivityCenter.stop(task) }
        return .result(dialog: "Stopped everything.")
    }
}

/// For the Action Button: opens the voice screen, which waits for the person to speak. Nothing is sent until they do.
struct TalkToRickIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Rick"
    static let description = IntentDescription("Opens Rick's voice screen, which listens when you speak. Nothing is sent until you do.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor func perform() async throws -> some IntentResult {
        RickRuntime.shared.open(.voice)
        return .result()
    }
}

struct OpenChatIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Chat"
    static let description = IntentDescription("Opens one of your chats in Rick, so you can read it and carry on.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Chat", requestValueDialog: "Which chat?") var target: ChatEntity

    @MainActor func perform() async throws -> some IntentResult {
        RickRuntime.shared.open(.chat(target.id))
        return .result()
    }
}

struct OpenMemoryIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Memory"
    static let description = IntentDescription("Opens the list of what Rick remembers about you.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Memory", requestValueDialog: "Which memory?") var target: MemoryEntity

    @MainActor func perform() async throws -> some IntentResult {
        RickRuntime.shared.open(.memory(fact: target.id))
        return .result()
    }
}

struct OpenRoutineIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Routine"
    static let description = IntentDescription("Opens Rick's routines.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Routine", requestValueDialog: "Which routine?") var target: RoutineEntity

    @MainActor func perform() async throws -> some IntentResult {
        RickRuntime.shared.open(.routines)
        return .result()
    }
}

struct FindChatsIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Chats"
    static let description = IntentDescription("Finds your past chats with Rick by what was said or what they are called.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Search", requestValueDialog: "What should Rick look for?") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Find chats about \(\.$text)") }

    func perform() async throws -> some IntentResult & ReturnsValue<[ChatEntity]> {
        .result(value: try await ChatEntityQuery.find(text, in: RickRuntime.shared.sessions()))
    }
}

struct FindMemoryIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Memory"
    static let description = IntentDescription("Finds what Rick remembers about you, by shared words and by meaning.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Search", requestValueDialog: "What should Rick look for?") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Find memories about \(\.$text)") }

    func perform() async throws -> some IntentResult & ReturnsValue<[MemoryEntity]> {
        .result(value: try await MemoryEntityQuery.find(text, in: RickRuntime.shared.memory()))
    }
}

struct RunRoutineIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Routine"
    static let description = IntentDescription("Asks your Mac to run one of Rick's routines once now, without moving its schedule. It starts when the Mac is awake, and anything risky asks you first, on the Mac and here.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Routine", requestValueDialog: "Which routine should Rick run?") var routine: RoutineEntity

    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$routine)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do { try await RickRuntime.shared.routines().requestRun(routine.id) } catch { throw RickIntentError.failed(error.localizedDescription) }
        return .result(dialog: "Asked your Mac to run \(routine.name).")
    }
}

struct RickShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskRickIntent(), phrases: [
            "Ask \(.applicationName)", "Ask \(.applicationName) a question",
        ], shortTitle: "Ask Rick", systemImageName: "bubble.left")
        AppShortcut(intent: HandToMacIntent(), phrases: [
            "Give \(.applicationName) a task", "Tell \(.applicationName) to do something", "Hand a task to my Mac with \(.applicationName)",
        ], shortTitle: "Give Rick a Task", systemImageName: "macbook.and.iphone")
        AppShortcut(intent: StartVoiceIntent(), phrases: [
            "Talk to \(.applicationName)", "Start \(.applicationName) voice", "Start a voice chat with \(.applicationName)", "Listen, \(.applicationName)",
        ], shortTitle: "Talk to Rick", systemImageName: "waveform")
        AppShortcut(intent: StopEverythingIntent(), phrases: [
            "Stop everything in \(.applicationName)", "Stop \(.applicationName)",
        ], shortTitle: "Stop Everything", systemImageName: "stop.circle")
        AppShortcut(intent: OpenChatIntent(), phrases: ["Open a chat in \(.applicationName)", "Show a chat in \(.applicationName)"], shortTitle: "Open Chat", systemImageName: "bubble.left.and.text.bubble.right")
        AppShortcut(intent: RunRoutineIntent(), phrases: ["Run a routine in \(.applicationName)", "Run a \(.applicationName) routine"], shortTitle: "Run Routine", systemImageName: "clock.arrow.2.circlepath")
        AppShortcut(intent: FindMemoryIntent(), phrases: ["Search \(.applicationName) memory", "What does \(.applicationName) remember"], shortTitle: "Find Memory", systemImageName: "brain")
    }
}
