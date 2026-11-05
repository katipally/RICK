/// When a closed notch may open itself for an answer, and when a notch it opened may close again.
/// Nothing else opens it: approvals, failures and tool activity show in the pill below the closed notch.
struct NotchAutoOpen {
    /// The run that already had its one expansion.
    private var expandedRun: Int?

    mutating func shouldOpen(run: Int, isOpen: Bool, enabled: Bool, isCompactHandle: Bool, isListening: Bool) -> Bool {
        guard enabled, expandedRun != run, !isCompactHandle, !isListening else { return false }
        expandedRun = run
        return !isOpen
    }

    /// A close during a run is the user's choice for that run, unless the run's own send closed it.
    mutating func noteClosed(run: Int, bySend: Bool = false) { if !bySend { expandedRun = run } }

    static func mayCollapse(isAutoOpened: Bool, isResponding: Bool, isSpeaking: Bool, approvalPending: Bool,
                            pointerInside: Bool, hasDraft: Bool) -> Bool {
        guard !isResponding, !approvalPending else { return false }
        return !isAutoOpened || (!pointerInside && !hasDraft && !isSpeaking)
    }
}
