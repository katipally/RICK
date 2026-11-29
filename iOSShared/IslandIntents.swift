import AppIntents

/// Approve or Deny on a Live Activity. The system runs a `LiveActivityIntent` in the app's own process, so `perform` is the app's decision path, which checks the request's risk again before it allows anything.
struct DecideApprovalIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer a Mac request"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Request") var approvalID: String
    @Parameter(title: "Allow") var allow: Bool

    init() {}

    init(approvalID: String, allow: Bool) {
        self.approvalID = approvalID
        self.allow = allow
    }

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        let (approval, allow) = (approvalID, allow)
        await TaskActivityCenter.pressing(allow ? .approve : .deny) { _ = await RemoteActions.decide(approval, allow: allow) }
        #endif
        return .result()
    }
}

/// A suggested reply on a Live Activity: sends `text` as the person's message in the chat `thread`.
struct QuickReplyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Send a suggested reply"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Chat") var thread: String
    @Parameter(title: "Reply") var text: String

    init() {}

    init(thread: String, text: String) {
        self.thread = thread
        self.text = text
    }

    func perform() async throws -> some IntentResult {
        #if !RICK_WIDGET
        let (thread, text) = (thread, text)
        await TaskActivityCenter.pressing(.reply) { if await RemoteActions.reply(text, in: thread) { await TaskActivityCenter.answered(thread: thread) } }
        #endif
        return .result()
    }
}
