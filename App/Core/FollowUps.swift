import Foundation
import RChat
import REngine
import RHome
import RStore

/// Rick checking back on things for the person. Drafting only: nothing here sends.
///
/// A follow-up Rick scheduled (the `schedule` tool's `follow_up`) comes due and its task continues with the note. When that turn ends with a `Draft:` line, the person is offered
///    "Draft a nudge?", and Yes opens the draft in Mail's compose window (when an address is in play) or in the chat's composer. The person sends.
@MainActor
final class FollowUps {
    static let yesAction = "yes"
    static let lifetime: TimeInterval = 6 * 3_600
    static let titleLimit = 80
    private static let expectedLimit = 20
    private static let address = NSRegularExpression.constant(#"[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    enum Target: Equatable {
        case mail(URL)
        case composer(String)
    }

    private let center: ProactiveCenter
    private let tasks: TaskStore
    private let open: @MainActor (Target) -> Void
    private let now: @Sendable () -> Date
    /// Follow-ups that were told to continue and have not ended their turn yet, by task, with the note each carried.
    private var expected: [TaskID: String] = [:]
    private var order: [TaskID] = []
    private var watcher: Task<Void, Never>?

    init(center: ProactiveCenter, tasks: TaskStore,
         open: @escaping @MainActor (Target) -> Void, now: @escaping @Sendable () -> Date = { Date() }) {
        self.center = center; self.tasks = tasks; self.open = open; self.now = now
    }

    /// Follows the task events. A second call does nothing.
    func start() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in await self?.follow() }
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        (expected, order) = ([:], [])
    }

    private func follow() async {
        var backoff = ResubscribeBackoff()
        while !Task.isCancelled {
            guard let subscription = try? await tasks.subscribe(since: .max) else { return }
            var heard = false
            for await envelope in subscription.events { heard = true; await apply(envelope) }
            if heard { backoff.heard() } else { await backoff.wait() }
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
}
