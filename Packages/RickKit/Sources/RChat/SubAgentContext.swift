import Foundation

/// The sub-agent whose work is running. The gate reads it, so a child's actions are audited, and marked outward, on the child's own task.
enum SubAgentContext {
    @TaskLocal static var taskID: TaskID?
}
