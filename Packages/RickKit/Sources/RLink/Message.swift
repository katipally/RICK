import Foundation
import RCore

/// What a paired phone may ask the Mac. The server maps each case to an engine operation in one exhaustive switch, so a command added here
/// reaches nothing until that switch names it. A phone never names its own surface or device: the Mac stamps both from the authenticated link.
public enum LinkCommand: Codable, Sendable, Equatable {
    case run(goal: String)
    case resume(task: TaskID)
    case stop(task: TaskID)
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
    case ping(UInt64)
    case pong(UInt64)
}
