import AppIntents
import RChat
import REngine
import RHome

/// The request as the engine accepts it: trimmed, and 1 to `RickLimits.Goal.maxCharacters` characters.
private func checkedRequest(_ text: String) throws -> String {
    let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !request.isEmpty else { throw RickIntentError.emptyRequest }
    guard request.count <= RickLimits.Goal.maxCharacters else { throw RickIntentError.failed(String(localized: "Keep the request under \(RickLimits.Goal.maxCharacters.formatted()) characters.")) }
    return request
}

struct AskRickIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Rick"
    static let description = IntentDescription("Asks Rick a question or a quick request and gives back its answer. Anything that needs your approval is declined, since nobody is watching.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Request", requestValueDialog: "What do you want to ask Rick?") var text: String
    @Parameter(title: "Show in the notch", description: "Types it into Rick's chat and opens the notch, instead of answering here.", default: false) var showInNotch: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Rick \(\.$text)") { \.$showInNotch }
    }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let request = try checkedRequest(text)
        let services = try await RickRuntime.shared.ready()
        if showInNotch {
            services.manager.openChat()
            guard services.chat.sendWidgetPress(request) else { throw RickIntentError.failed(String(localized: "Rick is busy with another reply, or has no model ready.")) }
            return .result(value: "", dialog: "Sent to Rick.")
        }
        let answer = try await HeadlessTurn.answer(request, engine: services.engine)
        return .result(value: answer, dialog: "\(answer)")
    }
}

struct DelegateTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Give Rick a Task"
    static let description = IntentDescription("Starts a background task in Rick and returns its ID. Rick reports back when it is done, and asks in the notch before anything risky.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Goal", requestValueDialog: "What should Rick do?") var goal: String

    static var parameterSummary: some ParameterSummary {
        Summary("Give Rick the task \(\.$goal)")
    }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let brief = try checkedRequest(goal)
        let services = try await RickRuntime.shared.ready()
        guard let delegate = services.core.delegate else { throw RickIntentError.notReady }
        do {
            let started = try await delegate.start(brief: brief, userWords: brief, history: [], from: nil)
            return .result(value: started.id, dialog: "Started: \(started.title)")
        } catch let error as EngineError {
            throw RickIntentError.failed(error.message)
        }
    }
}

struct StopEverythingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Everything in Rick"
    static let description = IntentDescription("Stops Rick's reply, speech, background tasks, agents and browser.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        try await RickRuntime.shared.ready().stopEverything()
        return .result(dialog: "Stopped everything.")
    }
}

struct OpenRickIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Rick"
    static let description = IntentDescription("Opens Rick's notch on the screen under the pointer.")
    static let supportedModes: IntentModes = .background

    @MainActor func perform() async throws -> some IntentResult {
        try await RickRuntime.shared.ready().manager.openChat()
        return .result()
    }
}

struct RickShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskRickIntent(), phrases: [
            "Ask \(.applicationName)", "Ask \(.applicationName) a question"
        ], shortTitle: "Ask Rick", systemImageName: "bubble.left")
        AppShortcut(intent: DelegateTaskIntent(), phrases: [
            "Give \(.applicationName) a task", "Tell \(.applicationName) to do something", "Start a task in \(.applicationName)"
        ], shortTitle: "Give Rick a Task", systemImageName: "checklist")
        AppShortcut(intent: StopEverythingIntent(), phrases: [
            "Stop everything in \(.applicationName)", "\(.applicationName) stop everything", "Stop \(.applicationName)"
        ], shortTitle: "Stop Everything", systemImageName: "stop.circle")
        AppShortcut(intent: OpenRickIntent(), phrases: ["Open \(.applicationName)"], shortTitle: "Open Rick", systemImageName: "rectangle.topthird.inset.filled")
        AppShortcut(intent: OpenChatIntent(), phrases: ["Open a chat in \(.applicationName)", "Show a chat in \(.applicationName)"], shortTitle: "Open Chat", systemImageName: "bubble.left.and.text.bubble.right")
        AppShortcut(intent: RunRoutineIntent(), phrases: ["Run a routine in \(.applicationName)", "Run a \(.applicationName) routine"], shortTitle: "Run Routine", systemImageName: "clock.arrow.2.circlepath")
        AppShortcut(intent: FindMemoryIntent(), phrases: ["Search \(.applicationName) memory", "What does \(.applicationName) remember"], shortTitle: "Find Memory", systemImageName: "brain")
    }
}
