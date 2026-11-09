import Foundation
import RChat
import REngine
import RHome
import RStore
import RTimeline
import RTools

/// Rick checking back on things for the person. Two producers, both drafting only: nothing here sends.
///
/// 1. A follow-up Rick scheduled (the `schedule` tool's `follow_up`, or a Yes below) comes due and its task continues with the note. When that turn ends with a `Draft:` line, the person is offered
///    "Draft a nudge?", and Yes opens the draft in Mail's compose window (when an address is in play) or in the chat's composer. The person sends.
/// 2. The digest found the person waiting on someone ("waiting for Sam's reply"): Rick offers to check tomorrow. Yes parks a task on a follow-up for 9:00 tomorrow.
@MainActor
final class FollowUps {
    static let yesAction = "yes"
    static let lifetime: TimeInterval = 6 * 3_600
    static let offerLifetime: TimeInterval = 24 * 3_600
    static let titleLimit = 80
    private static let expectedLimit = 20
    private static let offeredLimit = 200
    private static let address = NSRegularExpression.constant(#"[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    enum Target: Equatable {
        case mail(URL)
        case composer(String)
    }

    private let center: ProactiveCenter
    private let tasks: TaskStore
    private let isOn: @MainActor () -> Bool
    private let schedule: @MainActor (_ goal: String, _ note: String, _ when: Date) async throws -> Void
    private let open: @MainActor (Target) -> Void
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    /// Follow-ups that were told to continue and have not ended their turn yet, by task, with the note each carried.
    private var expected: [TaskID: String] = [:]
    private var order: [TaskID] = []
    private var offered: Set<String> = []
    private var watchers: [Task<Void, Never>] = []

    init(center: ProactiveCenter, tasks: TaskStore, isOn: @escaping @MainActor () -> Bool, schedule: @escaping @MainActor (String, String, Date) async throws -> Void,
         open: @escaping @MainActor (Target) -> Void, now: @escaping @Sendable () -> Date = { Date() }, calendar: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent }) {
        self.center = center; self.tasks = tasks; self.isOn = isOn; self.schedule = schedule; self.open = open; self.now = now; self.calendar = calendar
    }

    /// Follows the task events and the digest. A second call does nothing.
    func start(items: AsyncStream<[DigestItem]>?) {
        guard watchers.isEmpty else { return }
        watchers = [Task { [weak self] in await self?.follow() }]
        if let items { watchers.append(Task { [weak self] in for await batch in items { self?.consider(batch) } }) }
    }

    func stop() {
        watchers.forEach { $0.cancel() }
        watchers = []
        for id in offered { center.withdraw(id: id) }
        (expected, order, offered) = ([:], [], [])
    }

    private func follow() async {
        while !Task.isCancelled {
            guard let subscription = try? await tasks.subscribe(since: .max) else { return }
            var heard = false
            for await envelope in subscription.events { heard = true; await apply(envelope) }
            if !heard { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    // MARK: - A follow-up comes due

    /// A follow-up's time came: its task continues with `note`, and its reply is watched for a draft.
    func expect(task: TaskID, note: String) {
        guard expected.updateValue(note, forKey: task) == nil else { return }
        order.append(task)
        if order.count > Self.expectedLimit { expected[order.removeFirst()] = nil }
    }

    func apply(_ envelope: EventEnvelope) async {
        guard case .turnEnded(let status, _) = envelope.event, let note = expected[envelope.taskID] else { return }
        expected[envelope.taskID] = nil
        order.removeAll { $0 == envelope.taskID }
        guard status == .completed, let report = try? await tasks.task(envelope.taskID)?.report, let reply = FollowUpReply.parse(report) else { return }
        submit(Self.suggestion(task: envelope.taskID, note: note, reply: reply, now: now()), reply: reply, note: note)
    }

    private func submit(_ suggestion: Suggestion, reply: FollowUpReply.Parsed, note: String) {
        let target = Self.target(note: note, reply: reply)
        center.submit(suggestion) { [weak self] action in if action == Self.yesAction { self?.open(target) } }
    }

    static func suggestion(task: TaskID, note: String, reply: FollowUpReply.Parsed, now: Date) -> Suggestion {
        let said = reply.statement.map { PromiseWatcher.line($0, limit: Self.titleLimit) } ?? ""
        let sentence = said.last.map { ".!?…".contains($0) } ?? true ? said : said + "."
        let title = said.isEmpty ? String(localized: "Still waiting. Draft a nudge?") : String(localized: "\(sentence) Draft a nudge?")
        return Suggestion(id: "follow-up.\(task).\(Int(now.timeIntervalSince1970))", kind: .followUp, urgency: .urgent, confidence: 0.9, title: title,
                          detail: note.isEmpty ? nil : String(localized: "Your follow-up: \(PromiseWatcher.line(note, limit: 160))"), links: .init(taskId: task), expires: now.addingTimeInterval(lifetime),
                          actions: [.init(id: yesAction, label: String(localized: "Yes"), role: .primary)])
    }

    /// Mail's compose window when an address was named, with the draft as the body. Otherwise the chat's composer, asking Rick to tidy the draft: sending it there only reaches Rick.
    static func target(note: String, reply: FollowUpReply.Parsed) -> Target {
        let text = [note, reply.statement ?? "", reply.draft].joined(separator: " ")
        guard let range = address.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap({ Range($0.range, in: text) }) else {
            return .composer(String(localized: "Tidy this nudge so I can send it: \(reply.draft)"))
        }
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = String(text[range])
        parts.queryItems = [URLQueryItem(name: "body", value: reply.draft)]
        return parts.url.map(Target.mail) ?? .composer(String(localized: "Tidy this nudge so I can send it: \(reply.draft)"))
    }

    // MARK: - Waiting on someone

    func consider(_ items: [DigestItem]) {
        guard isOn() else { return }
        let (at, calendar) = (now(), calendar())
        for item in items {
            guard let (suggestion, goal, note, when) = Self.offer(for: item, now: at, calendar: calendar), offered.insert(suggestion.id).inserted else { continue }
            if offered.count > Self.offeredLimit { offered.remove(offered.first!) }
            center.submit(suggestion) { [weak self] action in
                guard action == Self.yesAction, let self else { return }
                do { try await schedule(goal, note, when) } catch { RickLog.error("A follow-up could not be set: \(error.localizedDescription)") }
            }
        }
    }

    /// An open loop about waiting on someone, as a quiet offer to check tomorrow at 9:00, with what the task will be told. Nil for anything else.
    static func offer(for item: DigestItem, now: Date, calendar: Calendar) -> (Suggestion, goal: String, note: String, when: Date)? {
        guard item.kind == .openLoop, item.confidence >= Promises.minConfidence, !item.text.isEmpty, FollowUpReply.isWaiting(item.text + " " + item.quote),
              let when = PromiseTime.when(in: "tomorrow", now: now, calendar: calendar) else { return nil }
        let said = PromiseWatcher.line(item.text, limit: 160)
        let suggestion = Suggestion(id: "follow-up.loop." + item.id, kind: .followUp, urgency: .low, confidence: item.confidence, title: String(localized: "Want me to check on this tomorrow?"),
                                    detail: item.appName.isEmpty ? said : "\(item.appName): \(said)", links: .init(frameId: item.frameID.map(String.init)),
                                    expires: now.addingTimeInterval(offerLifetime), audience: .fyi, actions: [.init(id: yesAction, label: String(localized: "Yes"), role: .primary)])
        return (suggestion, "Follow up: \(said)", "Check whether this has been answered yet: \(said)", when)
    }

    /// Parks a task of Rick's own on a follow-up, so the scheduler continues it with the note when `when` comes. It runs as a background task: the same approvals and Sentinel rules apply, and
    /// the note forbids sending.
    static func park(goal: String, note: String, when: Date, core: RickCore) async throws {
        let record = TaskRecord(origin: TaskRecord.backgroundOrigin, goal: goal, status: .waiting, progress: "Waiting for your follow-up.")
        _ = try await core.taskStore.create(record, events: [.taskCreated(goal: goal, origin: record.origin), .taskStatus(status: .waiting, reason: "follow-up")])
        let service = ScheduleService(reminders: core.reminderStore, waits: core.waitStore, routines: core.routineStore, tasks: core.taskStore, taskID: record.id)
        do { _ = try await service.add(ScheduleRequest(kind: .followUp, note: note, when: when)) }
        catch {
            _ = try? await core.taskStore.update(record.id) { record in
                record.status = .cancelled; record.outcome = .cancelled; record.updatedAt = .now
                return [.turnEnded(status: .cancelled, outcome: .cancelled), .taskStatus(status: .cancelled, reason: "follow-up not set")]
            }
            throw error
        }
    }
}
