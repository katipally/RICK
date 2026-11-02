import Foundation
import RCore

/// What a paired phone may ask the Mac. The server maps each case to an engine operation in one exhaustive switch, so a command added here
/// reaches nothing until that switch names it. A phone never names its own surface or device: the Mac stamps both from the authenticated link.
public enum LinkCommand: Codable, Sendable, Equatable {
    /// `key` is chosen by the phone once per message and sent again unchanged on every retry, so the Mac starts the task once however many times it hears it.
    case run(goal: String, key: String? = nil)
    case resume(task: TaskID)
    case stop(task: TaskID)
    /// Adds a message to a task that is running now. It joins the task after the step in progress.
    case steer(task: TaskID, text: String)
    /// Replays events with `seq` above `since`, then follows live. `task` nil follows every task.
    case subscribe(task: TaskID?, since: UInt64)
    case approve(id: String, decision: ApprovalDecision)
    case approvals
    case tasks(limit: Int)
    case task(id: TaskID)
    case setStayAwake(Bool)
    /// Asks without changing: answers `.stayAwake`.
    case stayAwakeStatus
    case registerPush(PushRegistration)
    /// Starts or stops the Mac's screen frames to this phone. Off until a phone asks, and it stops when the phone does, when its link closes, when macOS refuses or takes the permission back,
    /// or when the time limit passes. Asking again while it runs renews the limit, so the phone does that only on the person's tap.
    case screen(Bool)
    /// The rows of the phone's `@` list for what the person typed after it.
    case mentions(query: String)
}

/// One row of the phone's `@` list. The Mac picks the rows and says what text each one types into the message; the phone never reads the file, skill, contact, photo or window itself,
/// and a person's row carries a name and nothing else.
public struct LinkMention: Codable, Sendable, Equatable {
    public enum Group: String, Codable, Sendable, CaseIterable { case files, skills, attachments, apps, people, photos, windows }
    public static let limit = 30
    public var group: Group
    public var title: String
    /// A file's folder, what a skill does, when an attachment was saved, whether a photo result is an album or its date, or that a window is open.
    public var detail: String
    public var insert: String

    public init(group: Group, title: String, detail: String = "", insert: String) { self.group = group; self.title = title; self.detail = detail; self.insert = insert }
}

public enum LinkReply: Codable, Sendable, Equatable {
    case none
    case task(TaskRecord)
    case tasks([TaskRecord])
    /// `truncated`: events before the oldest retained one were pruned, so reload the task before following the tail.
    case subscribed(truncated: Bool)
    case approvals([ApprovalCard])
    /// False means another surface answered first.
    case answered(accepted: Bool)
    /// When stay-awake began, or nil when it is off.
    case stayAwake(since: Date?)
    case mentions([LinkMention])
    case screen(ScreenState)
}

public enum ScreenState: String, Codable, Sendable {
    case off, on
    /// Rick has no Screen Recording permission, so nothing was captured. It is granted on the Mac, never asked for from the phone.
    case needsPermission
    case unavailable
    /// The Mac stopped the screen on its own after the time limit; the phone has to ask again.
    case timedOut
}

/// One still of the Mac's screen, as JPEG.
public struct ScreenFrame: Codable, Sendable, Equatable {
    public var jpeg: Data
    public var width: Int
    public var height: Int
    public init(jpeg: Data, width: Int, height: Int) { self.jpeg = jpeg; self.width = width; self.height = height }
}

public enum LinkErrorCode: String, Codable, Sendable { case usage, notFound, unavailable, unsupported, internalError }

/// `overrun`: this phone fell too far behind and the stream stopped. Subscribe again with the last `seq` seen.
public enum StreamEnd: String, Codable, Sendable { case overrun, closed }

public enum ClientMessage: Codable, Sendable, Equatable {
    case hello(protocolVersion: Int)
    case request(id: Int, command: LinkCommand)
    /// Ends the stream a `subscribe` request opened.
    case cancel(id: Int)
    case ping(UInt64)
    case pong(UInt64)
}

public enum ServerMessage: Codable, Sendable, Equatable {
    case helloAck(macID: UUID, macName: String)
    case ok(id: Int, reply: LinkReply)
    case failure(id: Int, code: LinkErrorCode, message: String)
    case event(id: Int, envelope: EventEnvelope)
    case end(id: Int, reason: StreamEnd)
    /// Not tied to a request: sent only to a phone that turned the screen on, and dropped when the link is busy.
    case frame(ScreenFrame)
    /// Sent once to a phone whose screen the Mac stopped, with why: `needsPermission`, `unavailable` or `timedOut`.
    case screenEnded(ScreenState)
    case ping(UInt64)
    case pong(UInt64)
}
