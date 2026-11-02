import Foundation
import RCore

/// What the Lock Screen and Dynamic Island show: how many tasks run, the newest one's goal, and the approval that runs out first.
/// The Mac encodes this into Live Activity pushes and the phone builds it from its own feed, so both read one definition. Only an approval's action is
/// carried, never its summary, because a locked phone shows it to anyone who looks.
public struct RunActivity: Codable, Hashable, Sendable {
    public struct Ask: Codable, Hashable, Sendable {
        public var id: String
        public var action: String
        public var expiresAt: Date
    }

    /// The type name ActivityKit matches a push-to-start payload against; the phone's attributes type must have exactly this name.
    public static let attributesType = "RickActivityAttributes"
    public static let textLimit = 120

    public var running: Int
    public var title: String
    public var ask: Ask?

    /// Nil when nothing runs or waits, which ends the activity. `goals` are the live tasks' goals, oldest first. O(n).
    public init?(goals: [String], asks: [ApprovalCard]) {
        let soonest = asks.min { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) }
        guard let headline = goals.last ?? soonest?.action else { return nil }
        running = goals.count
        title = String(headline.prefix(Self.textLimit))
        ask = soonest.map { Ask(id: $0.id, action: String($0.action.prefix(Self.textLimit)), expiresAt: $0.expiresAt) }
    }
}

/// Folds the engine's events into the activity the Mac pushes. Starts empty, so a task already running when the Mac starts is not shown until it changes.
public struct RunActivityTracker: Sendable {
    private var live: [(id: TaskID, goal: String)] = []
    private var asks: [String: ApprovalCard] = [:]
    public private(set) var state: RunActivity?

    public init() {}

    /// O(live tasks) per event.
    public mutating func apply(_ envelope: EventEnvelope) {
        switch envelope.event {
        case .taskCreated(let goal, _): live.removeAll { $0.id == envelope.taskID }; live.append((envelope.taskID, goal))
        case .taskStatus(let status, _), .turnEnded(let status, _): if Self.over.contains(status) { live.removeAll { $0.id == envelope.taskID } }
        case .approvalRequested(let id, let tool, let action, let summary, let risk, let expiresAt):
            asks[id] = ApprovalCard(id: id, taskID: envelope.taskID, tool: tool, action: action, summary: summary, risk: risk, expiresAt: expiresAt)
        case .approvalResolved(let id, _, _): asks[id] = nil
        default: return
        }
        state = RunActivity(goals: live.map(\.goal), asks: Array(asks.values))
    }

    private static let over: Set<TaskStatus> = [.completed, .failed, .cancelled, .paused]
}
