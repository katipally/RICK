import Foundation

/// The sub-agent whose work is running. The gate reads it, so a child's actions are audited, and marked outward, on the child's own task.
public enum SubAgentContext {
    @TaskLocal package static var taskID: TaskID?

    /// True while a card's tap runs its call. A tool may read it to treat the call as the person's own action, such as skipping a card for a change they can undo; a call that always asks keeps asking.
    /// Work the call starts that outlives it, a task a tap launched, is not the person's own action, so `detached` clears it.
    @TaskLocal public static var tapped = false

    /// Runs `start` with no turn, sub-agent or card tap around it, for work that outlives the turn that began it and must not report to, be audited as, or be allowed what that turn was.
    public static func detached<T>(_ start: () -> T) -> T { TurnClock.$current.withValue(nil) { $taskID.withValue(nil) { $tapped.withValue(false, operation: start) } } }
}
