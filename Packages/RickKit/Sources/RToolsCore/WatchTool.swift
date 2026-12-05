import Foundation
import FoundationModels
import RChat
import RHome
import RStore

@Generable public enum WatchAction: String, Sendable { case add, list, pause, resume, delete }

@Generable public struct WatchArguments: Sendable {
    @Guide(description: "add a repeated check; list, pause, resume, delete by id") public var action: WatchAction
    @Guide(description: "From list") public var id: String?
    @Guide(description: "add: short name, such as Flight price") public var title: String?
    @Guide(description: "add: what to check and what counts as news") public var instructions: String?
    @Guide(description: "add: check every N minutes, at least 15") public var every_minutes: Int?
    @Guide(description: "add: or once a day at 24-hour time, such as 08:30") public var daily_at: String?
    @Guide(description: "with daily_at: weekdays, weekends or mon,wed,fri. Omit for every day") public var days: String?
    @Guide(description: "only check from this 24-hour time, such as 09:00") public var active_from: String?
    @Guide(description: "only check until this 24-hour time, such as 18:00") public var active_until: String?
    @Guide(description: "a public page; runs only when its text changed") public var check_url: String?
    @Guide(description: "an absolute file path; runs only when the file changed") public var check_file: String?
}

/// Things to check again and again, such as a price or a page, each run as a background task that reports only when something changed.
/// Adding one always shows a card: it runs a model on its own later, with nobody watching.
public struct WatchTool: Tool, ReadOnlyCall {
    public let name = "watch"
    public let description = "Check something again and again, such as a price or a page, and report only when it changes. Not for a one-off reminder: that is schedule."
    static let listLimit = 20
    let agenda: AgendaStore
    let gate: ToolGate
    let now: @Sendable () -> Date
    let zone: @Sendable () -> TimeZone
    /// False on the iPhone, which cannot read the Mac's files.
    let allowsFiles: Bool

    public init(agenda: AgendaStore, gate: ToolGate, now: @escaping @Sendable () -> Date, zone: @escaping @Sendable () -> TimeZone, allowsFiles: Bool) {
        self.agenda = agenda; self.gate = gate; self.now = now; self.zone = zone; self.allowsFiles = allowsFiles
    }

    public func isReadOnly(_ a: WatchArguments) -> Bool { a.action == .list }

    public func call(arguments a: WatchArguments) async throws -> String {
        let planned = Planned<AgendaDraft>()
        return try await gate.run(name, a.action.rawValue, Page.clip(a.title ?? a.id ?? "", 60), ask: { try await ask(a, planned) }) {
            do {
                switch a.action {
                case .list: return try await list()
                case .add:
                    let added = try await agenda.add(try planned.take(), now: now())
                    return "Watch \(added.id) added: \(added.title).\n\(line(added))\nIt reports only when something changes. Tell the user."
                case .pause, .resume:
                    let found = try await watch(a)
                    guard let changed = try await agenda.setStatus(found.id, a.action == .pause ? .paused : .open, now: now()) else { throw ChatError.invalidRequest("No watch with id \(found.id).") }
                    return "Watch \(changed.id) is \(a.action == .pause ? "paused" : "on"): \(changed.title)."
                case .delete:
                    let found = try await watch(a)
                    _ = try await agenda.remove(found.id)
                    return "Deleted watch \(found.id): \(found.title)."
                }
            } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
        }
    }

    private func ask(_ a: WatchArguments, _ planned: Planned<AgendaDraft>) async throws -> Ask? {
        switch a.action {
        case .list: return nil
        case .add:
            let draft = planned.keep(try draft(a))
            do { try AgendaStore.validate(draft, now: now()) } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
            var lines = ["Watch “\(Page.clip(draft.title, 120))”", "When: " + draft.cadence.summary(in: zone()) + (draft.activeHours.map { ", only " + Self.window($0) } ?? "")]
            switch draft.check {
            case .page(let url)?: lines.append("Runs only when this page changes: \(url.absoluteString)")
            case .file(let path)?: lines.append("Runs only when this file changes: \(path)")
            case .some(WatchCheck.none), nil: lines.append("Runs every time.")
            }
            lines.append("\n" + Page.clip(draft.note, 400))
            lines.append("\nIt runs on its own with Rick's usual tools and tells you only when something changes. Anything that needs an approval is declined.")
            return Ask(lines.joined(separator: "\n"), .system, askEveryTime: true)
        case .pause, .resume:
            let found = try await watch(a)
            return Ask("\(a.action == .pause ? "Pause" : "Resume") watch “\(Page.clip(found.title, 120))”", .reversibleWrite, workspace: SubAgentContext.tapped)
        case .delete:
            let found = try await watch(a)
            return Ask("Delete watch “\(Page.clip(found.title, 120))”", .destructive)
        }
    }

    private func draft(_ a: WatchArguments) throws -> AgendaDraft {
        guard let title = a.title.nonEmpty else { throw ChatError.invalidRequest("Give title, a short name for the watch.") }
        guard let instructions = a.instructions.nonEmpty else { throw ChatError.invalidRequest("Give instructions: what to check and what counts as news.") }
        let cadence: Cadence
        if let minutes = a.every_minutes {
            guard a.daily_at.nonEmpty == nil else { throw ChatError.invalidRequest("Give every_minutes or daily_at, not both.") }
            cadence = .every(seconds: max(minutes, 0) * 60)
        } else if let at = a.daily_at.nonEmpty {
            guard let clock = Self.clock(at) else { throw ChatError.invalidRequest("daily_at takes a 24-hour time such as 08:30.") }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone()
            let when = calendar.date(bySettingHour: clock / 60, minute: clock % 60, second: 0, of: now()) ?? now()
            do { cadence = try Cadence.fromWords(a.days.nonEmpty ?? "daily", at: when, zone: zone()) } catch let error as AgendaError { throw ChatError.invalidRequest(error.message) }
        } else { throw ChatError.invalidRequest("Give every_minutes (at least \(Cadence.minimumWatchInterval / 60)) or daily_at.") }
        var hours: ActiveHours?
        if a.active_from.nonEmpty != nil || a.active_until.nonEmpty != nil {
            guard let from = Self.clock(a.active_from ?? "00:00"), let until = Self.clock(a.active_until ?? "00:00") else { throw ChatError.invalidRequest("active_from and active_until take 24-hour times such as 09:00.") }
            hours = ActiveHours(startMinute: from, endMinute: until)
        }
        let check: WatchCheck
        if let address = a.check_url.nonEmpty {
            guard let url = URL(string: address), WebGuard.allows(url) else { throw ChatError.invalidRequest("check_url must be a public web page.") }
            check = .page(url)
        } else if let path = a.check_file.nonEmpty {
            guard allowsFiles else { throw ChatError.invalidRequest("Watching a file works on the Mac only.") }
            check = .file((path as NSString).expandingTildeInPath)
        } else { check = .none }
        return AgendaDraft(kind: .watch, title: title, note: instructions, cadence: cadence, zone: nil, activeHours: hours, check: check)
    }

    private func list() async throws -> String {
        let all = try await agenda.list([.watch])
        guard !all.isEmpty else { return "No watches." }
        let rows = all.prefix(Self.listLimit).map { "\($0.id) | \($0.status.rawValue) | \(Page.clip($0.title, 80)) | \(line($0))" }
        return rows.joined(separator: "\n") + (all.count > Self.listLimit ? "\n(+\(all.count - Self.listLimit) more)" : "")
    }

    private func line(_ item: AgendaItem) -> String {
        let zone = item.timeZone(system: zone())
        let last = item.outcomeNote.map { ", last: " + Page.clip($0, 120) } ?? ""
        return item.cadence.summary(in: zone) + (item.activeHours.map { ", only " + Self.window($0) } ?? "") + (item.nextAt.map { ", next " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "") + last
    }

    private func watch(_ a: WatchArguments) async throws -> AgendaItem {
        guard let id = a.id.nonEmpty else { throw ChatError.invalidRequest("Give id from list.") }
        guard let found = try await agenda.item(id), found.kind == .watch, found.status != .done, found.status != .dismissed else { throw ChatError.invalidRequest("No watch with id \(id).") }
        return found
    }

    /// `09:30` on a 24-hour clock as minutes after midnight, nil for anything else.
    static func clock(_ text: String) -> Int? {
        guard let match = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: /(\d{1,2}):(\d{2})/), let hour = Int(match.1), let minute = Int(match.2), hour < 24, minute < 60 else { return nil }
        return hour * 60 + minute
    }

    static func window(_ hours: ActiveHours) -> String {
        String(format: "%02d:%02d to %02d:%02d", hours.startMinute / 60, hours.startMinute % 60, hours.endMinute / 60, hours.endMinute % 60)
    }
}

@Generable public enum WatchReportOutcome: String, Sendable { case no_change, progress, done, blocked, needs_attention }

@Generable public struct WatchReportArguments: Sendable {
    public var outcome: WatchReportOutcome
    @Guide(description: "what you found, in a sentence or two") public var summary: String
    @Guide(description: "a short stable key for this news, such as price-412, so the same news is not sent twice") public var matter: String?
}

/// How a watch run says what it found. Every run must call it once; the code decides whether the person hears of it.
public struct WatchReportTool: Tool {
    public let name = "watch_report"
    public let description = "Report this watch run's result. Call once, at the end."
    let report: @Sendable (WatchOutcome, String, String?) async -> Void

    public init(report: @escaping @Sendable (WatchOutcome, String, String?) async -> Void) { self.report = report }

    public func call(arguments a: WatchReportArguments) async throws -> String {
        let outcome: WatchOutcome = switch a.outcome {
        case .no_change: .noChange
        case .progress: .progress
        case .done: .done
        case .blocked: .blocked
        case .needs_attention: .needsAttention
        }
        await report(outcome, a.summary, a.matter.nonEmpty)
        return "Reported. End your turn now."
    }
}
