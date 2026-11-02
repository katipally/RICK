import Foundation
import RCore

/// One task as the chat shows it: what was asked, and Rick's reply folded from the task's events.
struct Turn: Identifiable, Equatable {
    let id: TaskID
    var goal: String
    var status: TaskStatus
    var reply: Reply
    var createdAt: Date
    var updatedAt: Date
    /// Newest event folded in, so an event delivered twice (live and replayed) changes nothing the second time.
    var seq: UInt64 = 0
    var hasEvents = false

    var isLive: Bool { [.queued, .running, .waiting, .needsApproval, .needsInput].contains(status) }
}

/// Everything the phone knows about the Mac's tasks, built only from `TaskRecord`s and `EventEnvelope`s. Pure, so reconnect and replay are testable without a link.
struct Feed: Equatable {
    private(set) var turns: [Turn] = []
    private(set) var approvals: [String: ApprovalCard] = [:]
    /// Newest `seq` seen across all tasks: where a reconnect resumes.
    private(set) var cursor: UInt64 = 0
    private var position: [TaskID: Int] = [:]

    func turn(_ id: TaskID) -> Turn? { position[id].map { turns[$0] } }

    var pendingApprovals: [ApprovalCard] { approvals.values.sorted { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) } }

    /// Takes the Mac's list. A cold feed starts following after the newest event the Mac holds; a warm one keeps its cursor so a reconnect replays what it missed. O(n log n).
    mutating func merge(_ records: [TaskRecord]) {
        if cursor == 0 { cursor = records.map(\.lastSeq).max() ?? 0 }
        for record in records {
            if var turn = turn(record.id) {
                turn.status = record.status; turn.updatedAt = record.updatedAt
                if !turn.hasEvents { turn.reply = Self.reply(of: record) }
                turns[position[record.id]!] = turn
            } else {
                turns.append(Turn(id: record.id, goal: record.goal, status: record.status, reply: Self.reply(of: record), createdAt: record.createdAt, updatedAt: record.updatedAt))
            }
        }
        turns.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        position = Dictionary(uniqueKeysWithValues: turns.enumerated().map { ($1.id, $0) })
    }

    /// Forgets what the events built for a task so its full history can be replayed into it.
    mutating func restart(_ id: TaskID) {
        guard let index = position[id] else { return }
        turns[index].reply = Reply(); turns[index].seq = 0; turns[index].hasEvents = false
    }

    /// The events were pruned on the Mac, so the task's saved report stands in for the part that is gone.
    mutating func fallBack(to record: TaskRecord) {
        guard let index = position[record.id], !turns[index].hasEvents else { return }
        turns[index].reply = Self.reply(of: record)
    }

    mutating func setApprovals(_ cards: [ApprovalCard]) { approvals = Dictionary(cards.map { ($0.id, $0) }) { $1 } }

    mutating func resolve(_ approval: String) { approvals[approval] = nil }

    mutating func apply(_ envelope: EventEnvelope) {
        cursor = max(cursor, envelope.seq)
        var turn = turn(envelope.taskID) ?? Turn(id: envelope.taskID, goal: "", status: .running, reply: Reply(), createdAt: envelope.at, updatedAt: envelope.at)
        guard envelope.seq > turn.seq else { return }
        turn.seq = envelope.seq; turn.updatedAt = envelope.at; turn.hasEvents = true
        switch envelope.event {
        case .taskCreated(let goal, _): turn.goal = goal
        case .taskStatus(let status, _), .turnEnded(let status, _): turn.status = status
        case .approvalRequested(let id, let tool, let action, let summary, let risk, let expiresAt):
            approvals[id] = ApprovalCard(id: id, taskID: envelope.taskID, tool: tool, action: action, summary: summary, risk: risk, expiresAt: expiresAt)
        case .approvalResolved(let id, _, _): approvals[id] = nil
        default: break
        }
        turn.reply.apply(envelope.event)
        if let index = position[turn.id] { turns[index] = turn } else { position[turn.id] = turns.count; turns.append(turn) }
    }

    private static func reply(of record: TaskRecord) -> Reply {
        record.report.isEmpty ? Reply() : Reply(text: record.report)
    }
}
