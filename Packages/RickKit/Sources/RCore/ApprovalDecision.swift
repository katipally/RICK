public enum ApprovalDecision: String, Codable, Sendable, Equatable {
    case allowOnce, alwaysAllow, deny
    /// Deny, and keep denying this action and scope without asking. Only a card for real mouse and keyboard control offers it.
    case denyAlways
    /// Allow, and keep allowing this action for the rest of its task, for its routine, or for an hour. Only a card that offers a scope sends these.
    case allowTask, allowRoutine, allowHour
}
