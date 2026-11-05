import Foundation

/// The sub-agent whose work is running. The gate reads it, so a child's actions are audited, and marked outward, on the child's own task.
public enum SubAgentContext {
    @TaskLocal package static var taskID: TaskID?

    /// Runs `start` with no turn or sub-agent around it, for work that outlives the turn that began it and must not report to, or be audited as, that turn.
    public static func detached<T>(_ start: () -> T) -> T { TurnClock.$current.withValue(nil) { $taskID.withValue(nil, operation: start) } }
}
