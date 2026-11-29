import ActivityKit
import Foundation

/// Rick's one Live Activity on the lock screen and in the Dynamic Island. It rotates between a voice conversation, a Mac task, a request waiting on the person and Rick's last reply, so everything that changes with
/// the source lives in `ContentState`, and the attributes stay the constants the activity was started with. Compiled into the app, which starts and updates it, and into the widget extension, which draws it.
struct RickTaskAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable, Sendable {
        case queued, running, waiting, needsApproval, needsInput, done, failed, stopped

        var isFinished: Bool { self == .done || self == .failed || self == .stopped }
    }

    /// What `ContentState.ref` names. Nil on the attributes is a Mac task, which is all an activity started before kinds existed can be.
    enum Kind: String, Codable, Hashable, Sendable {
        /// A Mac task the person started from this phone, or one waiting on them.
        case task
        /// A run of one of their routines on the Mac. It stops like a task.
        case routine
        /// Rick's last reply in a chat, streaming or with suggested answers; `ref` is the chat.
        case reply
        /// A spoken conversation with Rick on this phone. `ref` is empty.
        case voice
    }

    /// What the voice conversation is doing. `muted` is listening with the microphone closed.
    enum VoicePhase: String, Codable, Hashable, Sendable {
        case listening, thinking, speaking, paused, muted
    }

    /// The button the person just pressed, until its result lands. The activity cannot show a spinner on its own, so the view marks that button (`invalidatableContent`) while this is set.
    enum Pending: String, Codable, Hashable, Sendable {
        case stop, approve, deny, reply, mute, end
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

        /// What the activity shows now. For `.voice` the `phase` above is `.running` and means nothing.
        var kind: Kind = .task
        /// The task, or the chat for a reply. Empty for voice. This is what the buttons and the tap link name.
        var ref: String = ""
        /// The task's request, the chat's title, or "Rick" for voice. At most `maxTitle` characters.
        var title: String = ""
        var macName: String?
        /// Set for `.voice`.
        var voice: VoicePhase?
        /// Whether the microphone is closed. `voice == .muted` is only the case where Rick is listening, so the Mute toggle reads this.
        var muted: Bool?
        /// When the conversation began, for `Text(timerInterval:)`, which counts on its own with no update.
        var startedAt: Date?
        /// The last line or two of Rick's reply while it streams and for a moment after, at most `maxTail` characters, beginning with an ellipsis when cut at the front.
        var tail: String?
        var pending: Pending?
    }

    static let maxReplies = 3, maxReplyLength = 40, maxTail = 160, maxTitle = 80

    var taskID: String
    var title: String
    var macName: String?
    var kind: Kind?
}

extension RickTaskAttributes.ContentState {
    /// A field a sender that predates it left out reads as its default, so an update from an older build never fails to decode.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        phase = try values.decodeIfPresent(RickTaskAttributes.Phase.self, forKey: .phase) ?? .running
        detail = try values.decodeIfPresent(String.self, forKey: .detail) ?? ""
        stepsDone = try values.decodeIfPresent(Int.self, forKey: .stepsDone) ?? 0
        stepsTotal = try values.decodeIfPresent(Int.self, forKey: .stepsTotal) ?? 0
        stopping = try values.decodeIfPresent(Bool.self, forKey: .stopping) ?? false
        approvalID = try values.decodeIfPresent(String.self, forKey: .approvalID)
        approvalInPlace = try values.decodeIfPresent(Bool.self, forKey: .approvalInPlace)
        replies = try values.decodeIfPresent([String].self, forKey: .replies)
        kind = try values.decodeIfPresent(RickTaskAttributes.Kind.self, forKey: .kind) ?? .task
        ref = try values.decodeIfPresent(String.self, forKey: .ref) ?? ""
        title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
        macName = try values.decodeIfPresent(String.self, forKey: .macName)
        voice = try values.decodeIfPresent(RickTaskAttributes.VoicePhase.self, forKey: .voice)
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted)
        startedAt = try values.decodeIfPresent(Date.self, forKey: .startedAt)
        tail = try values.decodeIfPresent(String.self, forKey: .tail)
        pending = try values.decodeIfPresent(RickTaskAttributes.Pending.self, forKey: .pending)
    }

    /// Where tapping the card goes: the voice screen, the request waiting, the chat of a reply, or the task. Routes are `DeepLink`'s.
    var link: URL? {
        switch kind {
        case .voice: URL(string: "rick://voice")
        case .reply: URL(string: "rick://chat/\(ref)")
        case .task, .routine: URL(string: "rick://\(phase == .needsApproval ? "approval" : "task")/\(ref)")
        }
    }
}
