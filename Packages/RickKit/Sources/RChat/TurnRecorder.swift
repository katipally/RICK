import Foundation
import RHome

/// Records one main-chat turn as a task so a crash leaves a task the restart policy can judge.
///
/// The live stream carries cumulative snapshots at up to 20 per second. Storage gets deltas, coalesced: text waits in memory until
/// `flushBytes` new bytes are owed or `interval` has passed since the last write, and always before a tool event, so order holds.
/// Every `snapshotEvery`th write of a stream is a full snapshot, so a replay whose oldest events were pruned still holds the whole text.
/// Cost: recording is O(1) per snapshot; a write is O(new text) plus an O(text so far) prefix check, so a reply of n bytes costs
/// O(n / flushBytes) rows and O(n^2 / flushBytes) comparison. A reply is bounded by the model's token limit.
public actor TurnRecorder {
    private struct Channel {
        var written = ""
        var latest = ""
        var writes = 0
        var owed: Int { latest.utf8.count - written.utf8.count }

        mutating func next(every: Int, delta: (String) -> RickEvent, snapshot: (String) -> RickEvent) -> RickEvent? {
            guard latest != written else { return nil }
            writes += 1
            defer { written = latest }
            guard writes % every != 0, latest.utf8.starts(with: written.utf8) else { return snapshot(latest) }
            return delta(String(decoding: latest.utf8.dropFirst(written.utf8.count), as: UTF8.self))
        }
    }

    public nonisolated let taskID: TaskID
    private let store: any TaskStoring
    private let interval: Duration
    private let flushBytes: Int
    private let snapshotEvery: Int
    private var text = Channel()
    private var thinking = Channel()
    private var lastWrite = ContinuousClock.now
    private var failed = false
    private var reportLead = ""

    private init(taskID: TaskID, store: any TaskStoring, interval: Duration, flushBytes: Int, snapshotEvery: Int) {
        self.taskID = taskID; self.store = store; self.interval = interval
        self.flushBytes = max(flushBytes, 1); self.snapshotEvery = max(snapshotEvery, 2)
    }

    /// Nil when the task cannot be created. The chat then runs without one, since nothing can be restarted or repeated.
    public static func begin(goal: String, origin: String = TaskRecord.chatOrigin, conversation: String? = nil, store: any TaskStoring, interval: Duration = .seconds(1), flushBytes: Int = 4096, snapshotEvery: Int = 100) async -> TurnRecorder? {
        let record = TaskRecord(origin: origin, goal: String((goal.allSatisfy(\.isWhitespace) ? "Message with attachments" : goal).prefix(6000)), conversation: conversation)
        do {
            _ = try await store.create(record, events: [.taskCreated(goal: record.goal, origin: record.origin), .taskStatus(status: .running, reason: nil), .turnStarted(attempt: 1)])
        } catch {
            RickLog.error("Could not record the chat turn: \(error.localizedDescription)")
            return nil
        }
        return TurnRecorder(taskID: record.id, store: store, interval: interval, flushBytes: flushBytes, snapshotEvery: snapshotEvery)
    }

    /// Records a rerun into a task the journal already moved back to `running`.
    public static func attach(to taskID: TaskID, store: any TaskStoring, interval: Duration = .seconds(1), flushBytes: Int = 4096, snapshotEvery: Int = 100) -> TurnRecorder {
        TurnRecorder(taskID: taskID, store: store, interval: interval, flushBytes: flushBytes, snapshotEvery: snapshotEvery)
    }

    /// Takes the events the chat folds into its reply. Lifecycle events are written by `begin` and `finish`, not here.
    public func record(_ event: RickEvent) async {
        switch event {
        case .textSnapshot(let latest): text.latest = latest
        case .thinkingSnapshot(let latest): thinking.latest = latest
        case .toolStarted(let name, _, _, _):
            await write([event]) { $0.pendingTool = name; $0.progress = "Running \(name). If Rick restarts, check what is already done before repeating it." }
            return
        case .steered, .childStarted, .childEnded, .turnStats, .outcome, .notice, .toolDetail, .answered, .widget, .widgetUpdate, .image, .modelFailure: await write([event]); return
        case .toolFinished(let name, _, _, _, _):
            let progress = "\(name) finished."
            await write([event, .checkpoint(progress: progress)]) { $0.pendingTool = nil; $0.progress = progress }
            return
        default: return
        }
        if text.owed + thinking.owed >= flushBytes || ContinuousClock.now - lastWrite >= interval { await write([]) }
    }

    /// Starts the task's report with `line`, ahead of what the model said, for something the person must not miss in a result that reads as a success.
    /// The reply text so far, which a long job keeps as its progress note.
    public func latestText() -> String { text.latest }

    public func lead(with line: String) { reportLead = line + "\n\n" }

    public func finish(_ end: ReplyEnd) async {
        let outcome = end.outcome
        let report = String((reportLead + text.latest).prefix(4000))
        await write(end.closing + [.taskStatus(status: outcome.status, reason: outcome.rawValue)]) {
            $0.status = outcome.status; $0.outcome = outcome; $0.pendingTool = nil; $0.report = report
        }
    }

    /// Writes the owed text and `events` in one transaction. A task that is no longer running takes nothing.
    private func write(_ events: [RickEvent], _ change: @escaping @Sendable (inout TaskRecord) -> Void = { _ in }) async {
        var all = [text.next(every: snapshotEvery, delta: { .textDelta(text: $0) }, snapshot: { .textSnapshot(text: $0) }),
                   thinking.next(every: snapshotEvery, delta: { .thinkingDelta(text: $0) }, snapshot: { .thinkingSnapshot(text: $0) })].compactMap { $0 }
        all += events
        lastWrite = .now
        guard !all.isEmpty else { return }
        let sent = all
        do {
            _ = try await store.update(taskID) { record in
                guard record.status.isWorking else { return [] }
                change(&record); record.updatedAt = .now
                return sent
            }
        } catch {
            guard !failed else { return }
            failed = true
            RickLog.error("Could not record the chat turn: \(error.localizedDescription)")
        }
    }
}
