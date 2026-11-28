import AppIntents

@MainActor private func open(_ link: DeepLink) async throws {
    _ = try await RickRuntime.shared.ready()
    await link.show()
}

struct OpenChatIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Chat"
    static let description = IntentDescription("Opens Rick's notch on one of your chats, so you can read it and carry on.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Chat", requestValueDialog: "Which chat?") var target: ChatEntity

    @MainActor func perform() async throws -> some IntentResult {
        try await open(.chat(target.id))
        return .result()
    }
}

struct OpenMemoryIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Memory"
    static let description = IntentDescription("Opens the list of what Rick remembers about you.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Memory", requestValueDialog: "Which memory?") var target: MemoryEntity

    @MainActor func perform() async throws -> some IntentResult {
        try await open(.memory(fact: target.id))
        return .result()
    }
}

struct OpenRoutineIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Routine"
    static let description = IntentDescription("Opens one of Rick's routines.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Routine", requestValueDialog: "Which routine?") var target: RoutineEntity

    @MainActor func perform() async throws -> some IntentResult {
        try await open(.routine(target.id))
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
    static let description = IntentDescription("Starts one of Rick's routines now, as its scheduled run with no check and without moving its schedule. Anything that needs your approval waits in the notch and on your iPhone.")
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Routine", requestValueDialog: "Which routine should Rick run?") var routine: RoutineEntity

    static var parameterSummary: some ParameterSummary { Summary("Run \(\.$routine)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do { try await RickRuntime.shared.startRoutine(routine.id) }
        catch let error as RickIntentError { throw error }
        catch { throw RickIntentError.failed(error.localizedDescription) }
        return .result(dialog: "Started \(routine.name).")
    }
}
