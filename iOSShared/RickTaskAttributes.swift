import ActivityKit
import Foundation

/// A Mac task on the lock screen and in the Dynamic Island. Compiled into the app, which starts and updates it, and into the widget extension, which draws it.
struct RickTaskAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable, Sendable {
        case queued, running, waiting, needsApproval, needsInput, done, failed, stopped

        var isFinished: Bool { self == .done || self == .failed || self == .stopped }
    }

    struct ContentState: Codable, Hashable, Sendable {
        var phase: Phase
        /// What the Mac is doing now, the request it waits on, or how the task ended. Short, since an activity carries 4 KB in all.
        var detail: String
        var stepsDone: Int
        /// Zero while the Mac has not planned the steps.
        var stepsTotal: Int
        /// Stop was pressed and the Mac has not stopped yet.
        var stopping: Bool
    }

    var taskID: String
    var title: String
    var macName: String?
}
