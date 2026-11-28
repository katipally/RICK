import Foundation
import os

/// The replies a task's last answer suggested, held from the end of its turn until the notice for its end is written. Memory only: a relaunch in between loses them, and the notice goes without buttons.
public final class TaskReplies: Sendable {
    public static let shared = TaskReplies()
    /// Notices are written within moments, so what outgrows this was never going to be asked for.
    private static let cap = 64
    private let held = OSAllocatedUnfairLock<[TaskID: [String]]>(initialState: [:])

    public func hold(_ replies: [String], for task: TaskID) {
        held.withLock {
            guard !replies.isEmpty else { $0[task] = nil; return }
            if $0.count >= Self.cap { $0.removeAll() }
            $0[task] = replies
        }
    }

    public func take(_ task: TaskID) -> [String] { held.withLock { $0.removeValue(forKey: task) } ?? [] }
}
