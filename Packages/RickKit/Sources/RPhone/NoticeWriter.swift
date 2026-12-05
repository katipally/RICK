import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync

/// Writes the "needs you", question, "nudge" and reply notices (D7). The finished and failed notice is staged by `MacWorkRelay` with the task's last write, so it is not written here.
/// A notice is written only when `enabled` says the person wants task updates, `rules` lets its kind reach the iPhone, an iPhone has been seen lately, and they are away from the Mac or using the phone.
@MainActor
public final class NoticeWriter {
    private struct Budget: Codable { var day: String, count: Int }
    private nonisolated static let budgetKey = "nudge.budget"
    /// An iPhone that opened Rick this recently is in the person's hand: it gets the notice whether or not they left the Mac.
    private static let phoneActive: TimeInterval = 600

    private let sync: any Syncing
    private let database: RickDatabase
    private let enabled: @MainActor () -> Bool
    private let away: @MainActor () -> Bool
    private let rules: @MainActor () -> PhoneSettings
    private let now: @Sendable () -> Date

    public init(sync: any Syncing, database: RickDatabase, enabled: @escaping @MainActor () -> Bool, away: @escaping @MainActor () -> Bool,
                rules: @escaping @MainActor () -> PhoneSettings = { PhoneSettings() }, now: @escaping @Sendable () -> Date = { .now }) {
        self.sync = sync; self.database = database; self.enabled = enabled; self.away = away; self.rules = rules; self.now = now
    }

    /// `way` says what the phone may do with the request from its alert (`RemoteApprovalPolicy`), which picks the alert's buttons.
    public func needsYou(title: String, task: TaskID? = nil, approval: String, way: RemoteApprovalPolicy.Way = .never) async {
        guard rules().sendApprovals, await wanted() else { return }
        let kind: WorkNotice.Kind = switch way {
        case .direct: .needsYouQuick
        case .faceID: .needsYouSecure
        case .never: .needsYou
        }
        await write(WorkNotice(kind: kind, title: Self.shown(title), taskID: task, approvalID: approval, createdAt: now()))
    }

    /// A task's question has no request to open, so the notice names the task as the phone knows it (the Mac's own id differs for a task a phone started). `replies` are the choices the question offered.
    public func question(title: String, task: TaskID, replies: [String] = []) async {
        guard rules().sendQuestions, await wanted() else { return }
        let shownTask = try? await database.reader.read { db in try String.fetchOne(db, sql: "SELECT id FROM mac_task WHERE id = ? OR engine_task = ? LIMIT 1", arguments: [task, task]) }
        await write(WorkNotice(kind: .question, title: Self.shown(title), taskID: shownTask ?? task, createdAt: now(), replies: replies))
    }

    /// Rick's finished answer in `thread`. The notice is named by `message`, so an answer settled twice alerts once. `text` is redacted, stripped of markup and clipped at a word.
    public func reply(thread: String, message: String, text: String, replies: [String] = []) async {
        guard rules().sendSummaries, await wanted() else { return }
        let line = NoticePreview.line(Redaction.redact(text), limit: WorkLimits.titleMax)
        guard !line.isEmpty else { return }
        let notice = WorkNotice(kind: .reply, title: line, taskID: thread, createdAt: now(), replies: replies)
        guard let key = try? await database.writer.mappedWrite({ db in try notice.stage(in: db, id: message) }) else { return }
        await sync.enqueue([key])
    }

    /// At most the owner's suggestions per day. The caller has already passed the quiet-hours and Focus checks. `reminder` is the agenda id of a reminder's nudge, which the phone also alerts for itself.
    public func nudge(_ line: String, reminder: String? = nil) async {
        let rule = rules()
        guard rule.sendSuggestions, rule.suggestionsPerDay > 0, await wanted() else { return }
        let stamp = now(), day = stamp.formatted(.iso8601.year().month().day()), perDay = rule.suggestionsPerDay
        let key = try? await database.writer.mappedWrite { db -> SyncKey? in
            var budget = try Data.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [Self.budgetKey]).flatMap { try? JSONDecoder().decode(Budget.self, from: $0) } ?? Budget(day: day, count: 0)
            if budget.day != day { budget = Budget(day: day, count: 0) }
            guard budget.count < perDay else { return nil }
            budget.count += 1
            try db.execute(sql: "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", arguments: [Self.budgetKey, try JSONEncoder().encode(budget)])
            return try WorkNotice(kind: .nudge, title: Self.shown(line), taskID: reminder, createdAt: stamp).stage(in: db)
        }
        if let key { await sync.enqueue([key]) }
    }

    private func write(_ notice: WorkNotice) async {
        guard let key = try? await database.writer.mappedWrite({ db in try notice.stage(in: db) }) else { return }
        await sync.enqueue([key])
    }

    private func wanted() async -> Bool {
        guard enabled() else { return false }
        let stamp = now(), left = away()
        let phone = try? await database.reader.read { db in
            try Row.fetchOne(db, sql: "SELECT state, heartbeat_at FROM presence WHERE platform = 'ios' ORDER BY heartbeat_at DESC LIMIT 1").map { (active: $0["state"] as String == "active", seen: $0["heartbeat_at"] as Date) }
        }
        guard let phone, stamp.timeIntervalSince(phone.seen) < WorkLimits.projectionPresenceWindow else { return false }
        return left || (phone.active && stamp.timeIntervalSince(phone.seen) < Self.phoneActive)
    }

    private nonisolated static func shown(_ text: String) -> String { MacStepMapper.clip(Redaction.redact(text), WorkLimits.titleMax) }
}
