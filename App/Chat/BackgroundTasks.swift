import CryptoKit
import Foundation
import Observation
import RChat
import REngine
import RHome
import RStore

extension Notification.Name {
    /// Posted for every task event, so a view of tasks or of a routine's runs refreshes on a change instead of on a timer. Views coalesce bursts (`ChangeFeed`).
    static let rickTasksChanged = Notification.Name("RickTasksChanged")
}

/// How long to wait before following an event stream again after it ended without an event: 1 s, doubling to 30 s, and back to 1 s once an event arrives. A stream that ends for good costs a wake every 30 s, not every second.
struct ResubscribeBackoff {
    static let first = Duration.seconds(1)
    static let ceiling = Duration.seconds(30)
    private var next = first

    mutating func heard() { next = Self.first }

    mutating func wait() async {
        try? await Task.sleep(for: next)
        next = min(next * 2, Self.ceiling)
    }
}

/// Follows the work nobody waits for, the tasks the chat handed off and routine runs, from the same event stream every client reads, and turns what happens to them into notices, a question to answer and a count of what finished unseen.
/// What a command line chat answers is not followed: the terminal shows it.
@MainActor @Observable
final class BackgroundTasks {
    struct Question: Equatable, Identifiable {
        let id: TaskID
        let title: String
        let text: String
        let options: [String]
    }

    /// Newest first, at most `limit`.
    private(set) var items: [BackgroundSummary] = []
    /// Tasks that finished while nobody looked, for the closed notch to say so.
    private(set) var unseenFinished = 0
    /// The newest task that finished unseen, for the closed notch to name.
    private(set) var lastFinishedTitle: String?
    /// Some task has not ended: it is working, waiting, queued or paused.
    var hasActive: Bool { items.contains(where: \.isActive) }
    /// The oldest task still waiting on an answer.
    var activeQuestion: Question? {
        items.last { $0.status == .needsInput && $0.question != nil && !dismissed.contains($0.id) }.map { Question(id: $0.id, title: $0.title, text: $0.question ?? "", options: options[$0.id] ?? []) }
    }
    /// What the newest task that this chat handed off still asks, or nil when none waits. O(tasks).
    func openQuestion(in conversation: String?) -> String? {
        items.first { $0.status == .needsInput && $0.conversation == conversation }?.question
    }
    /// Tasks whose answer is on its way, so a second tap or a spoken answer on top of it is not delivered again.
    private(set) var answering: Set<TaskID> = []
    /// Questions the person put away. The task keeps waiting, and the strip offers the card again.
    private(set) var dismissed: Set<TaskID> = []
    @ObservationIgnored var delegate: (any TaskDelegating)?
    /// Sees every notice as it happens, for a surface such as speech that reports away from the screen.
    @ObservationIgnored var onNotice: ((BackgroundNotice) -> Void)?
    /// Called when a task ends or parks and none is left working, so what they held open (the browser) can close.
    @ObservationIgnored var onAllSettled: (() -> Void)?
    /// Called when the person starts a background task or first opens the Tasks inbox, so a first ask for notification permission lands while they are looking. A routine run never calls it.
    @ObservationIgnored var onStarted: (() -> Void)?
    /// Called with a task and the note it should keep when it ends or asks something, so the result lands where it was asked for: the chat that started it, or for a routine, its agent's thread or today's chat.
    @ObservationIgnored var onChatNote: ((_ task: TaskRecord, _ step: ToolStep) -> Void)?

    static let limit = 50
    @ObservationIgnored private let store: TaskStore
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// The newest event applied to each background task. Events at or below it are already in its record.
    @ObservationIgnored private var seen: [TaskID: UInt64] = [:]
    @ObservationIgnored private var options: [TaskID: [String]] = [:]
    /// The last status a notice went out for, so the several events of one ending say it once.
    @ObservationIgnored private var told: [TaskID: TaskStatus] = [:]
    @ObservationIgnored private var unreported: [TaskID] = []
    @ObservationIgnored private let questionLifetime: Duration
    @ObservationIgnored private var expiries: [TaskID: Task<Void, Never>] = [:]
    /// Tasks stopped because nobody answered, so their ending is told as that.
    @ObservationIgnored private var expired: Set<TaskID> = []

    /// Whether a task of this origin reports back when it ends.
    static func reports(_ origin: String) -> Bool { TurnSource(origin: origin).reportsBack }

    init(store: TaskStore, questionLifetime: Duration = .seconds(24 * 3600)) { self.store = store; self.questionLifetime = questionLifetime }

    func start() {
        guard watch == nil else { return }
        watch = Task { [weak self] in await self?.follow() }
    }

    private func follow() async {
        // A first look replays nothing: the seed holds the past, and what lands between the two is skipped by its sequence number.
        // A subscriber that lags past the store's buffer is ended, so it picks up again after the newest event it applied.
        var cursor: UInt64?
        var seeded = false
        var backoff = ResubscribeBackoff()
        while !Task.isCancelled {
            guard let subscription = try? await store.subscribe(since: cursor ?? .max) else {
                RickLog.error("Background tasks could not follow the event stream.")
                await backoff.wait()
                continue
            }
            if !seeded || subscription.truncated { await seed(reseed: seeded); seeded = true }
            var heard = false
            for await envelope in subscription.events {
                heard = true
                cursor = max(cursor ?? 0, envelope.seq)
                NotificationCenter.default.post(name: .rickTasksChanged, object: nil)
                await apply(envelope)
            }
            if heard { backoff.heard() } else { await backoff.wait() }
        }
    }

    /// Loads the recent tasks. After a lag gap (`reseed`), a task whose status moved while nobody listened is told now, as its events would have told it.
    func seed(reseed: Bool = false) async {
        let records = ((try? await store.recent(limit: Self.limit, excluding: TaskRecord.chatOrigin)) ?? []).filter { Self.reports($0.origin) }
        for record in records {
            seen[record.id] = max(seen[record.id] ?? 0, record.lastSeq)
            if !reseed { told[record.id] = record.status }
        }
        items = records.map(BackgroundSummary.init)
        for item in items where item.status == .needsInput && item.question != nil { expire(item.id, after: questionLifetime - .seconds(Date.now.timeIntervalSince(item.updatedAt))) }
        if reseed {
            for record in records where told[record.id] != record.status {
                if record.status == .needsInput {
                    guard let question = items.first(where: { $0.id == record.id })?.question else { continue }
                    told[record.id] = .needsInput
                    notify(record.id, .question(question, options: options[record.id] ?? []))
                } else { await settle(record.id, record.status) }
            }
        }
        let kept = Set(items.map(\.id))
        seen = seen.filter { kept.contains($0.key) }
        told = told.filter { kept.contains($0.key) }
        options = options.filter { kept.contains($0.key) }
    }

    func apply(_ envelope: EventEnvelope) async {
        let id = envelope.taskID
        if case .taskCreated(let goal, let origin) = envelope.event {
            guard Self.reports(origin) else { return }
            seen[id] = envelope.seq
            upsert(BackgroundSummary(id: id, title: BackgroundSummary.title(of: goal), status: .running, progress: String(localized: "Starting"), updatedAt: envelope.at))
            if TurnSource(origin: origin) != .routine { onStarted?() }
            await refresh(id)
            return
        }
        guard let last = seen[id], envelope.seq > last else { return }
        seen[id] = envelope.seq
        switch envelope.event {
        case .checkpoint(let progress):
            if let item = items.first(where: { $0.id == id }) { upsert(BackgroundSummary(id: id, title: item.title, status: item.status, outcome: item.outcome, progress: progress, report: item.report, updatedAt: envelope.at, conversation: item.conversation)) }
        case .question(_, let text, let choices):
            options[id] = choices
            dismissed.remove(id)
            expire(id, after: questionLifetime)
            await refresh(id)
            told[id] = .needsInput
            notify(id, .question(text, options: choices))
            writeBack(id, name: String(localized: "Task asks"), status: .done, text: text)
        case .turnEnded(let status, _), .taskStatus(let status, _):
            await settle(id, status)
        default: break
        }
    }

    private func settle(_ id: TaskID, _ status: TaskStatus) async {
        await refresh(id)
        if status != .needsInput { expiries.removeValue(forKey: id)?.cancel(); answering.remove(id); dismissed.remove(id) }
        defer { if status != .running, status != .queued, !items.contains(where: { $0.status.isWorking || $0.status == .queued }) { onAllSettled?() } }
        switch status {
        case .running, .queued:
            told[id] = nil
        case .completed, .failed, .cancelled, .needsInput:
            if status != .needsInput { options[id] = nil }
            guard told[id] != status, let item = items.first(where: { $0.id == id }) else { return }
            told[id] = status
            let summary = status == .cancelled ? (expired.remove(id) != nil ? String(localized: "No answer came, so it was stopped") : String(localized: "Stopped")) : String((item.report.isEmpty ? item.progress : item.report).prefix(300))
            let ok = status == .completed && !summary.hasPrefix(BlockedRun.lead)
            notify(id, .finished(ok: ok, summary: summary))
            if status != .cancelled { writeBack(id, name: ok ? String(localized: "Task done") : String(localized: "Task failed"), status: ok ? .done : .failed, text: summary) }
            guard status != .cancelled, status != .needsInput else { return }
            unseenFinished += 1
            lastFinishedTitle = item.title
            unreported.append(id)
        default: break
        }
    }

    private func refresh(_ id: TaskID) async {
        if let record = try? await store.task(id), Self.reports(record.origin) { upsert(BackgroundSummary(record)) }
    }

    private func upsert(_ summary: BackgroundSummary) {
        var next = items
        next.removeAll { $0.id == summary.id }
        next.insert(summary, at: next.firstIndex { $0.updatedAt <= summary.updatedAt } ?? next.endIndex)
        if next.count > Self.limit {
            for trimmed in next.suffix(next.count - Self.limit) { (seen[trimmed.id], told[trimmed.id], options[trimmed.id]) = (nil, nil, nil) }
            next.removeLast(next.count - Self.limit)
        }
        items = next
    }

    private func writeBack(_ id: TaskID, name: String, status: ToolStep.Status, text: String) {
        guard let onChatNote, let item = items.first(where: { $0.id == id }) else { return }
        Task { [store] in
            guard let record = try? await store.task(id), record.conversation != nil || record.origin == Routine.origin else { return }
            onChatNote(record, ToolStep(id: ToolStep.reportPrefix + id + ":" + status.rawValue, name: name, argument: item.title, status: status, result: text))
        }
    }

    private func notify(_ id: TaskID, _ kind: BackgroundNotice.Kind) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        onNotice?(BackgroundNotice(id: UUID().uuidString, taskID: id, title: item.title, kind: kind))
    }

    func markSeen() { unseenFinished = 0 }

    /// One line for the next message to the model about tasks that ended since it last heard, or "" when there are none. Asking clears them.
    func takeReportLine() -> String {
        let done = unreported.compactMap { id in items.first { $0.id == id } }
        unreported = []
        guard !done.isEmpty else { return "" }
        let listed = done.prefix(5).map { "\($0.id) \"\($0.title)\" \($0.status == .completed ? "done" : "failed")" }.joined(separator: "; ")
        return "Background tasks that ended since your last reply: \(listed). The user may already have seen them. Use tasks with op result to read one."
    }

    func answer(_ id: TaskID, text: String) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty, answering.insert(id).inserted else { return }
        send("answer", onFailure: { [weak self] in self?.answering.remove(id) }) { try await $0.steer(id, reply) }
    }

    /// A stable stand-in for a question, so a notification can name the question it asks without carrying its text.
    nonisolated static func digest(_ question: String) -> String {
        SHA256.hash(data: Data(question.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Answers the question whose digest is `asked` the way a tap in the notch does, but only while the task still waits on that very question. False means nothing was sent.
    @discardableResult
    func answer(_ id: TaskID, to asked: String, text: String) -> Bool {
        guard !asked.isEmpty, items.first(where: { $0.id == id && $0.status == .needsInput })?.question.map(Self.digest) == asked,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        answer(id, text: text)
        return true
    }

    func dismiss(_ id: TaskID) { dismissed.insert(id) }
    func reopen(_ id: TaskID) { dismissed.remove(id) }

    /// A question nobody answers within the lifetime stops its task, so it does not wait for good.
    private func expire(_ id: TaskID, after wait: Duration) {
        expiries[id]?.cancel()
        expiries[id] = Task { [weak self] in
            try? await Task.sleep(for: max(.zero, wait))
            guard !Task.isCancelled, let self else { return }
            expired.insert(id)
            stop(id)
        }
    }

    func stop(_ id: TaskID) { send("stop") { try await $0.stop(id) } }

    private func send(_ what: String, onFailure: (@MainActor () -> Void)? = nil, _ action: @escaping @Sendable (any TaskDelegating) async throws -> Void) {
        guard let delegate else { onFailure?(); return }
        Task { do { try await action(delegate) } catch { RickLog.error("Could not \(what) the background task: \(error.localizedDescription)"); onFailure?() } }
    }
}
