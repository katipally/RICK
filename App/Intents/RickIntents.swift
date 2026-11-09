import AppIntents
import RChat
import REngine
import RHome

/// The request as the engine accepts it: trimmed, and 1 to 6,000 characters.
private func checkedRequest(_ text: String) throws -> String {
    let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !request.isEmpty else { throw RickIntentError.emptyRequest }
    guard request.count <= 6000 else { throw RickIntentError.failed(String(localized: "Keep the request under 6,000 characters.")) }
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

enum TaskTarget: String, AppEnum {
    case auto, mac, sandbox

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Where to run"
    static let caseDisplayRepresentations: [TaskTarget: DisplayRepresentation] = [
        .auto: "Automatic", .mac: "This Mac", .sandbox: "Sandbox"
    ]
}

struct DelegateTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Give Rick a Task"
    static let description = IntentDescription("Starts a background task in Rick and returns its ID. Rick reports back when it is done, and asks in the notch before anything risky.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Goal", requestValueDialog: "What should Rick do?") var goal: String
    @Parameter(title: "Where to run", default: .auto) var target: TaskTarget

    static var parameterSummary: some ParameterSummary {
        Summary("Give Rick the task \(\.$goal)") { \.$target }
    }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let brief = try checkedRequest(goal)
        let services = try await RickRuntime.shared.ready()
        guard target != .sandbox || services.core.settingsFile.value.sandboxEnabled else { throw RickIntentError.sandboxUnavailable }
        guard let delegate = services.core.delegate else { throw RickIntentError.notReady }
        do {
            let started = try await delegate.start(brief: brief, userWords: brief, history: [], target: RChat.TaskTarget(rawValue: target.rawValue) ?? .auto, from: nil)
            return .result(value: started.id, dialog: "Started: \(started.title)")
        } catch let error as EngineError {
            throw RickIntentError.failed(error.message)
        }
    }
}

struct StopEverythingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Everything in Rick"
    static let description = IntentDescription("Stops Rick's reply, speech, background tasks, agents and browser. Time Travel capture stays as it was.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        try await RickRuntime.shared.ready().stopEverything()
        return .result(dialog: "Stopped everything.")
    }
}

struct SearchTimelineIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Time Travel"
    static let description = IntentDescription("Searches what was on your screen in the past, using the Time Travel history on this Mac. The search runs locally. The matches go only to the shortcut that asked.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    private static let limit = 5

    @Parameter(title: "Search for", requestValueDialog: "What do you want to find on your past screens?") var query: String

    static var parameterSummary: some ParameterSummary { Summary("Search Time Travel for \(\.$query)") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let words = try checkedRequest(query)
        let services = try await RickRuntime.shared.ready()
        guard services.core.settingsFile.value.timelineEnabled, let timeline = services.core.toolSystem.timeline else { throw RickIntentError.timelineOff }
        let found = try await timeline.search(words, from: nil, to: nil, app: nil, limit: Self.limit)
        guard !found.hits.isEmpty else { return .result(value: "", dialog: "Nothing on your timeline matches.") }
        let rows = found.hits.map { hit in
            let snippet = hit.snippet.filter { $0 != "\u{1}" && $0 != "\u{2}" }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return [hit.time.formatted(date: .abbreviated, time: .shortened), hit.app, hit.windowTitle, String(snippet.prefix(160))].filter { !$0.isEmpty }.joined(separator: " | ")
        }
        let top = found.hits[0]
        return .result(value: rows.joined(separator: "\n"), dialog: "Found \(found.hits.count) matches. The best one is in \(top.app), \(top.time.formatted(date: .abbreviated, time: .shortened)).")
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

struct OpenTimeTravelIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Time Travel"
    static let description = IntentDescription("Opens Rick's Time Travel tab, where you scroll back and search your past screens.")
    static let supportedModes: IntentModes = .background

    @MainActor func perform() async throws -> some IntentResult {
        try await RickRuntime.shared.ready().manager.openTimeTravel()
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
        AppShortcut(intent: SearchTimelineIntent(), phrases: [
            "Search \(.applicationName) Time Travel", "Search my screen history in \(.applicationName)"
        ], shortTitle: "Search Time Travel", systemImageName: "timeline.selection")
        AppShortcut(intent: OpenRickIntent(), phrases: ["Open \(.applicationName)"], shortTitle: "Open Rick", systemImageName: "rectangle.topthird.inset.filled")
        AppShortcut(intent: OpenTimeTravelIntent(), phrases: ["Open \(.applicationName) Time Travel", "Show my past screens in \(.applicationName)"], shortTitle: "Open Time Travel", systemImageName: "clock.arrow.circlepath")
    }
}
