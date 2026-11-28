import ActivityKit
import Foundation

/// A Mac task, a routine run or a reply waiting for an answer, on the lock screen and in the Dynamic Island. Compiled into the app, which starts and updates it, and into the widget extension, which draws it.
struct RickTaskAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable, Sendable {
        case queued, running, waiting, needsApproval, needsInput, done, failed, stopped

        var isFinished: Bool { self == .done || self == .failed || self == .stopped }
    }

    /// What `taskID` names. Nil is a Mac task, which is all an activity started before kinds existed can be.
    enum Kind: String, Codable, Hashable, Sendable {
        /// A Mac task the person started from this phone, or one waiting on them.
        case task
        /// A run of one of their routines on the Mac. It stops like a task.
        case routine
        /// Rick's last reply in a chat, with suggested answers; `taskID` is the chat.
        case reply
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
        /// The request the task waits on. Deny is always offered for it.
        var approvalID: String?
        /// True when Approve may be pressed in place (a low or medium risk request); otherwise it opens the app, where the person's face and the full hold are asked for.
        var approvalInPlace: Bool?
        /// Short answers Rick suggested, at most `maxReplies` of at most `maxReplyLength` characters, so they cost a few hundred bytes of the 4 KB.
        var replies: [String]?
    }

    static let maxReplies = 3, maxReplyLength = 40

    var taskID: String
    var title: String
    var macName: String?
    var kind: Kind?
}
