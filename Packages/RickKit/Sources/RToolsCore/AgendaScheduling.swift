import Foundation
import RChat
import RHome
import RStore

/// What the Mac's and the phone's schedulers share: reminders, timers and follow-ups are rows in the one agenda, read and written the same way. Each conformer adds what only its device can do.
public protocol AgendaScheduling: Scheduling {
    var agenda: AgendaStore { get }
    var now: @Sendable () -> Date { get }
    var zone: @Sendable () -> TimeZone { get }
    /// Whether this device continues a chat at a set time. Only the Mac runs follow-ups.
    var keepsFollowUps: Bool { get }
}

extension AgendaScheduling {
    /// Next fire times shown for a request.
    private static var shown: Int { 3 }
    /// Items `list` reads, soonest first. The tool shows fewer.
    private static var listed: Int { 200 }
    private static var horizon: TimeInterval { 366 * 86_400 }
    private static var scheduled: Set<AgendaKind> { [.reminder, .timer, .followUp] }

    // MARK: planning

    /// What a request means: the entry it would make and its cadence, checked, so `add` stores what `plan` showed.
    package func resolve(_ request: ScheduleRequest, taskID: TaskID?) throws -> (entry: ScheduleEntry, cadence: Cadence) {
        let zone = zone()
        guard request.when <= now().addingTimeInterval(Self.horizon) else { throw ChatError.invalidRequest("That is more than a year away.") }
        if request.kind == .followUp, !keepsFollowUps { throw ChatError.invalidRequest("Follow-ups run on the Mac. Set a reminder instead.") }
        do {
            let cadence = try request.repeats.map { try Cadence.fromWords($0, at: request.when, zone: zone) } ?? .once(request.when)
            try AgendaStore.validate(draft(request, cadence: cadence, chat: nil, taskID: taskID), now: now())
            let first = request.kind == .remind ? request.when : cadence.next(after: now(), in: zone)
            return (ScheduleEntry(id: "", kind: request.kind, title: Self.title(request), summary: cadence.repeats ? cadence.summary(in: zone) : "once", next: Self.fires(first, cadence, in: zone),
                                  isTimer: request.timer, repeats: cadence.repeats), cadence)
        } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
    }

    private static func title(_ request: ScheduleRequest) -> String { request.kind == .followUp ? request.note.clipped(characters: AgendaStore.maxTitle) : request.title }

    private func draft(_ request: ScheduleRequest, cadence: Cadence, chat: String?, taskID: TaskID?) -> AgendaDraft {
        switch request.kind {
        case .remind: AgendaDraft(kind: request.timer ? .timer : .reminder, title: request.title, note: request.note, cadence: cadence, chatID: chat, taskID: taskID)
        case .followUp: AgendaDraft(kind: .followUp, title: Self.title(request), note: request.note, cadence: cadence, chatID: chat, taskID: taskID)
        }
    }

    /// `first` and the times after it, at most `shown`. O(shown).
    public static func fires(_ first: Date?, _ cadence: Cadence, in zone: TimeZone) -> [Date] {
        var times = first.map { [$0] } ?? []
        while times.count < shown, let last = times.last, let next = cadence.next(after: last, in: zone) { times.append(next) }
        return times
    }

    // MARK: acting

    /// Stores a resolved request. `chat` and `taskID` tie it to the chat or task that set it.
    package func commit(_ request: ScheduleRequest, planned: ScheduleEntry, cadence: Cadence, chat: String?, taskID: TaskID?) async throws -> ScheduleEntry {
        do {
            let added = try await agenda.add(draft(request, cadence: cadence, chat: chat, taskID: taskID), now: now())
            var entry = planned
            entry.id = added.id; entry.title = added.title
            return entry
        } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
    }

    public func list() async throws -> [ScheduleEntry] {
        let zone = zone()
        return try await agenda.list(Self.scheduled).prefix(Self.listed).filter(\.isLive).map { Self.entry($0, system: zone) }
    }

    public func entry(_ id: String) async throws -> ScheduleEntry? {
        try await live(id).map { Self.entry($0, system: zone()) }
    }

    /// A live reminder, timer or follow-up by id. A watch belongs to the `watch` tool.
    package func live(_ id: String) async throws -> AgendaItem? {
        try await agenda.item(id).flatMap { $0.isLive && Self.scheduled.contains($0.kind) ? $0 : nil }
    }

    /// A reminder surfaced and not yet finished says it is due, whether or not it repeats.
    package static func entry(_ item: AgendaItem, system: TimeZone) -> ScheduleEntry {
        let zone = item.timeZone(system: system)
        let summary = (item.notifiedAt != nil ? "due, " : "") + (item.cadence.repeats ? item.cadence.summary(in: zone) : "once")
        return ScheduleEntry(id: item.id, kind: item.kind == .followUp ? .followUp : .remind, title: item.title, summary: summary, next: item.nextAt.map { fires($0, item.cadence, in: zone) } ?? [],
                             isTimer: item.kind == .timer, repeats: item.cadence.repeats)
    }

    /// Dismisses a live reminder, timer or follow-up and returns what it was.
    public func cancel(_ id: String) async throws -> ScheduleEntry? {
        guard let item = try await live(id), try await agenda.setStatus(id, .dismissed, now: now()) != nil else { return nil }
        var entry = Self.entry(item, system: zone())
        entry.next = []
        return entry
    }

    public func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard let item = try await live(id) else { return nil }
        do {
            let cadence = try Self.cadence(after: change, was: item.cadence, next: item.nextAt, in: item.timeZone(system: zone()))
            return try await agenda.edit(id, title: change.title, note: change.note, cadence: cadence, activeHours: nil, now: now()).map { Self.entry($0, system: zone()) }
        } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
    }

    /// The cadence after an edit, nil when it stays: `repeats` with `when` replaces it as `add` reads them, and a lone `when` moves a once item or the clock time of a daily one.
    private static func cadence(after change: ScheduleEdit, was old: Cadence, next: Date?, in zone: TimeZone) throws -> Cadence? {
        guard let when = change.when ?? (change.repeats != nil ? next : nil) else {
            if change.repeats != nil { throw ChatError.invalidRequest("Give when with repeats, the first time it runs.") }
            return nil
        }
        if let repeats = change.repeats { return repeats == "once" ? .once(when) : try Cadence.fromWords(repeats, at: when, zone: zone) }
        switch old {
        case .once: return .once(when)
        case .daily(_, _, let weekdays):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.hour, .minute], from: when)
            return .daily(hour: parts.hour ?? 0, minute: parts.minute ?? 0, weekdays: weekdays)
        case .every: throw ChatError.invalidRequest("Give repeats with when to change how often it runs.")
        }
    }
}
