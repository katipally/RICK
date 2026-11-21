public enum ApprovalDecision: String, Codable, Sendable, Equatable {
    case allowOnce, alwaysAllow, deny
    /// Allow, and keep allowing this action for the rest of its task, for its routine, or for an hour. Only a card that offers a scope sends these.
    case allowTask, allowRoutine, allowHour
}
