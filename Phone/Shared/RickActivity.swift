import ActivityKit
import AppIntents
import RLink

/// The one Live Activity: tasks running and the approval that runs out first. The type name is what a push-to-start from the Mac names, so it must match `RunActivity.attributesType`.
struct RickActivityAttributes: ActivityAttributes {
    typealias ContentState = RunActivity
}

/// Where the Lock Screen buttons land. The app sets `answer` when it launches; a Live Activity intent always runs in the app's process, never the widget's.
enum ApprovalBridge {
    nonisolated(unsafe) static var answer: (@Sendable (String, Bool) async -> Void)?
}

/// Allow is for this one action only: remembering "always" is a decision made on the Mac. From a locked phone it first asks for Face ID, Touch ID or the passcode.
struct AllowOnceIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Allow once"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Approval") var approval: String

    init() {}
    init(approval: String) { self.approval = approval }

    func perform() async throws -> some IntentResult {
        await ApprovalBridge.answer?(approval, true)
        return .result()
    }
}

/// Saying no is always safe, so it needs no unlock.
struct DenyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Deny"
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: "Approval") var approval: String

    init() {}
    init(approval: String) { self.approval = approval }

    func perform() async throws -> some IntentResult {
        await ApprovalBridge.answer?(approval, false)
        return .result()
    }
}
