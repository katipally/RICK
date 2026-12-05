import RChat
import RStore
import SwiftUI

/// Where a snoozed reminder comes back.
enum SnoozeChoice: CaseIterable, Identifiable {
    case quarterHour, hour, tomorrow
    var id: Self { self }

    var label: String {
        switch self {
        case .quarterHour: String(localized: "In 15 minutes")
        case .hour: String(localized: "In 1 hour")
        case .tomorrow: String(localized: "Tomorrow morning")
        }
    }

    /// Tomorrow morning is 9:00 the next day in `calendar`.
    func until(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .quarterHour: now.addingTimeInterval(900)
        case .hour: now.addingTimeInterval(3600)
        case .tomorrow: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: 1, to: now) ?? now) ?? now.addingTimeInterval(86_400)
        }
    }
}

/// The agenda as Activity shows it: reminders that came due, what Rick watches, what is scheduled and what ended.
@MainActor @Observable
final class ActivityModel {
    private(set) var due: [AgendaItem] = []
    private(set) var watching: [AgendaItem] = []
    private(set) var scheduled: [AgendaItem] = []
    /// Newest first.
    private(set) var ended: [AgendaItem] = []
    private(set) var loaded = false
    var error: String?
    let store: AgendaStore?
    /// Ends the chat or task a removed follow-up was holding, so it does not wait for good.
    private let release: (TaskID) async -> Void
    @ObservationIgnored private let now: () -> Date

    init(store: AgendaStore?, release: @escaping (TaskID) async -> Void = { _ in }, now: @escaping () -> Date = { Date() }) {
        self.store = store; self.release = release; self.now = now
    }

    var isEmpty: Bool { due.isEmpty && watching.isEmpty && scheduled.isEmpty && ended.isEmpty }
    /// The soonest time a scheduled item comes due, which moves it to Needs you with no event to say so. `scheduled` is ordered by `nextAt`.
    var nextDueAt: Date? { scheduled.lazy.filter(\.isLive).compactMap(\.nextAt).first }

    /// Reads the whole agenda once and sorts it into its parts. O(n log n) for n items, most of it the store's ordering.
    func load() async {
        guard let store else { loaded = true; return }
        let moment = now()
        do {
            let items = try await store.list(Set(AgendaKind.allCases), includeEnded: true)
            var due: [AgendaItem] = [], watching: [AgendaItem] = [], scheduled: [AgendaItem] = [], ended: [AgendaItem] = []
            for item in items {
                if item.status == .done || item.status == .dismissed { ended.append(item) }
                else if item.kind == .watch { watching.append(item) }
                else if item.isLive && item.isDue(at: moment) { due.append(item) }
                else { scheduled.append(item) }
            }
            ended.sort { ($0.completedAt ?? $0.updatedAt) > ($1.completedAt ?? $1.updatedAt) }
            // An @Observable setter notifies even for an equal value, and a quiet refresh would redraw every row for nothing.
            if self.due != due { self.due = due }
            if self.watching != watching { self.watching = watching }
            if self.scheduled != scheduled { self.scheduled = scheduled }
            if self.ended != ended { self.ended = ended }
        } catch { self.error = error.localizedDescription }
        if !loaded { loaded = true }
    }

    func complete(_ item: AgendaItem) async { await change { _ = try await $0.complete(item.id, at: self.now()) } }
    func snooze(_ item: AgendaItem, _ choice: SnoozeChoice) async { await change { _ = try await $0.snooze(item.id, until: choice.until(from: self.now()), now: self.now()) } }
    /// Pauses an item or picks it up again; a paused watch does not run and a paused reminder does not come up.
    func setPaused(_ item: AgendaItem, _ paused: Bool) async { await change { _ = try await $0.setStatus(item.id, paused ? .paused : .open, now: self.now()) } }
    /// Whether the edit was saved. A refusal says why in `error`.
    func edit(_ item: AgendaItem, _ form: ReminderForm) async -> Bool {
        let cadence = form.cadence()
        let moved = cadence != ReminderForm(item).cadence()
        await change { _ = try await $0.edit(item.id, title: form.name, note: form.note, cadence: moved ? cadence : nil, activeHours: nil, now: self.now()) }
        return error == nil
    }
    func remove(_ item: AgendaItem) async {
        await change { _ = try await $0.remove(item.id) }
        if error == nil, item.kind == .followUp, let task = item.taskID { await release(task) }
    }

    private func change(_ body: (AgendaStore) async throws -> Void) async {
        guard let store else { return }
        do { try await body(store); error = nil } catch { self.error = error.localizedDescription }
        await load()
    }

    /// "Next: Mon, Nov 9 at 9:00 AM, ..." for the next three times the cadence fires in `zone`; nil when it never fires again. O(1) per time, O(7) for a daily one.
    static func preview(_ cadence: Cadence, in zone: TimeZone, after now: Date = .now) -> String? {
        var times: [Date] = [], cursor = now
        while times.count < 3, let next = cadence.next(after: cursor, in: zone) {
            times.append(next)
            guard cadence.repeats else { break }
            cursor = next
        }
        guard !times.isEmpty else { return nil }
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone)
        let list = times.map { $0.formatted(style) }.formatted(.list(type: .and, width: .narrow))
        return String(localized: "Next: \(list)", comment: "Next few times a reminder comes up")
    }

    /// Where a scheduled item stands: finished, off, snoozed, due, or when it comes next.
    static func nextLine(_ item: AgendaItem, system: TimeZone = .autoupdatingCurrent) -> String {
        let zone = item.timeZone(system: system)
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone)
        switch item.status {
        case .done: return String(localized: "Done \((item.completedAt ?? item.updatedAt).formatted(style))")
        case .dismissed: return String(localized: "Dismissed")
        case .paused: return String(localized: "Off")
        case .snoozed where item.nextAt != nil: return String(localized: "Snoozed until \(item.nextAt!.formatted(style))")
        case .open, .snoozed: break
        }
        // The cadence summary beside this line already gives a daily time, so a date on that time needs only the date.
        func stamp(_ date: Date) -> String {
            guard case .daily(let hour, let minute, _) = item.cadence else { return date.formatted(style) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return date.formatted(calendar.component(.hour, from: date) == hour && calendar.component(.minute, from: date) == minute ? Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone) : style)
        }
        if item.kind != .followUp, let surfaced = item.notifiedAt { return String(localized: "Due \(stamp(surfaced))") }
        guard let next = item.nextAt else { return String(localized: "Nothing more") }
        return item.kind == .followUp ? String(localized: "Next run \(stamp(next))") : String(localized: "Reminds \(stamp(next))")
    }

    /// A watch's cadence and when it last looked: "Every day at 9 AM, checked 2 hours ago", or paused.
    static func watchLine(_ item: AgendaItem) -> String {
        let cadence = item.cadence.summary(in: item.timeZone())
        if item.status == .paused { return String(localized: "\(cadence), paused", comment: "A watch's schedule, then that it is paused") }
        guard let checked = item.outcomeAt else { return String(localized: "\(cadence), not checked yet", comment: "A watch's schedule, then that it has not run") }
        return String(localized: "\(cadence), checked \(checked.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))", comment: "A watch's schedule, then how long ago it last checked")
    }
}

extension WatchOutcome {
    var title: String {
        switch self {
        case .noChange: String(localized: "No change", comment: "A watch's last result")
        case .progress: String(localized: "Progress", comment: "A watch's last result")
        case .done: String(localized: "Done", comment: "A watch's last result")
        case .blocked: String(localized: "Blocked", comment: "A watch's last result")
        case .needsAttention: String(localized: "Needs a look", comment: "A watch's last result")
        }
    }

    var tone: RickTone {
        switch self {
        case .noChange: .neutral
        case .progress: .accent
        case .done: .success
        case .blocked, .needsAttention: .warning
        }
    }
}

/// What the edit form of a reminder, timer or follow-up holds. Kept apart from the view so the cadence it makes can be checked without one.
struct ReminderForm: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case every = "Every", daily = "Daily", once = "Once"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .every: String(localized: "Every", comment: "Reminder schedule: repeats at an interval")
            case .daily: String(localized: "Daily", comment: "Reminder schedule: at a time of day")
            case .once: String(localized: "Once", comment: "Reminder schedule: one time")
            }
        }
    }
    enum Unit: String, CaseIterable, Identifiable {
        case minutes, hours, days
        var id: String { rawValue }
        var seconds: Int { self == .minutes ? 60 : self == .hours ? 3600 : 86400 }
        var title: String {
            switch self {
            case .minutes: String(localized: "minutes", comment: "Unit of a reminder interval")
            case .hours: String(localized: "hours", comment: "Unit of a reminder interval")
            case .days: String(localized: "days", comment: "Unit of a reminder interval")
            }
        }
    }
    var name = ""
    var note = ""
    var kind = Kind.once
    var amount = 1
    var unit = Unit.hours
    var time = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now) ?? .now
    var days: Set<Int> = []
    var moment = Date.now.addingTimeInterval(3600)
    /// A follow-up continues a task with its note when the time comes.
    private(set) var isFollowUp = false
    private(set) var zone: TimeZone = .autoupdatingCurrent

    var canSave: Bool { !name.allSatisfy(\.isWhitespace) }

    func cadence(calendar: Calendar = .current) -> Cadence {
        switch kind {
        case .every: .every(seconds: max(amount, 1) * unit.seconds)
        case .daily: .daily(hour: calendar.component(.hour, from: time), minute: calendar.component(.minute, from: time), weekdays: days.sorted())
        case .once: .once(moment)
        }
    }
}

extension ReminderForm {
    /// The form of a saved item, so editing it starts from what it does now.
    init(_ item: AgendaItem, calendar: Calendar = .current) {
        self.init()
        isFollowUp = item.kind == .followUp
        zone = item.timeZone()
        name = item.title; note = item.note
        switch item.cadence {
        case .every(let seconds):
            kind = .every
            if seconds % 86_400 == 0 { amount = seconds / 86_400; unit = .days }
            else if seconds % 3_600 == 0 { amount = seconds / 3_600; unit = .hours }
            else { amount = max(seconds / 60, 1); unit = .minutes }
        case .daily(let hour, let minute, let weekdays):
            kind = .daily; days = Set(weekdays)
            time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? time
        case .once(let date):
            kind = .once; moment = item.nextAt ?? date
        }
    }
}

/// Every field a reminder takes, for editing one in place.
struct ReminderFormFields: View {
    @Binding var form: ReminderForm

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if form.isFollowUp {
                RickTextField("Name", text: $form.name)
                RickTextField("What should Rick do?", text: $form.note, lines: 2...6, returnInsertsNewline: true, writingTools: true)
            } else {
                RickTextField("What to remind you of", text: $form.name, lines: 1...3)
                RickTextField("Note (optional)", text: $form.note, lines: 1...4, returnInsertsNewline: true, writingTools: true)
                RickSegmented(label: "Schedule", options: ReminderForm.Kind.allCases, selection: $form.kind, title: \.title)
            }
            schedule
            if let line = ActivityModel.preview(form.cadence(), in: form.zone) { Text(line).settingsFootnote(.rickTextSecondary) }
        }
    }

    @ViewBuilder private var schedule: some View {
        switch form.kind {
        case .every:
            HStack(spacing: RickSpacing.md) {
                RickStepper(label: "Repeat every", value: $form.amount, range: 1...999)
                SettingsMenu(selection: $form.unit, options: ReminderForm.Unit.allCases, title: \.title)
            }
        case .daily:
            DatePicker("At", selection: $form.time, displayedComponents: .hourAndMinute)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: RickSpacing.xs)], alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(1...7, id: \.self) { day in
                    let chosen = form.days.contains(day)
                    Button { if chosen { form.days.remove(day) } else { form.days.insert(day) } } label: {
                        Text(Calendar.current.shortWeekdaySymbols[day - 1]).font(.rickCaption).lineLimit(1)
                            .foregroundStyle(chosen ? Color.rickTextPrimary : Color.rickTextSecondary)
                            .padding(.vertical, RickSpacing.xs).frame(maxWidth: .infinity)
                            .background(Capsule().fill(chosen ? Color.rickAccent : Color.rickSurface).overlay(Capsule().strokeBorder(Color.rickStroke)))
                            .rickHitTarget()
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            (form.days.isEmpty ? Text("Every day") : Text("Only the days chosen")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        case .once:
            DatePicker("At", selection: $form.moment, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
        }
    }
}
