import AppKit
import EventKit
import Foundation
import RChat
import RHome
import RSources

/// What the engine asks of the world. Every probe is read when it is needed, so a test swaps any of them and the clock.
@MainActor
struct AttentionEnvironment {
    var now: @MainActor () -> Date = { .now }
    var calendar: Calendar = .autoupdatingCurrent
    /// The events from `from` to `to`, or nil when Rick may not read the calendar, which puts the calendar to sleep.
    var events: @MainActor (_ from: Date, _ to: Date) async -> [AttentionEvent]? = { _, _ in nil }
    /// Whether the selected model runs off this Mac, or nil when none is selected.
    var modelLeavesMac: @MainActor () async -> Bool? = { nil }
    /// Verdicts for the items, nil when the model was not asked.
    var judge: @MainActor (_ items: [AttentionJudge.Item]) async -> [AttentionJudge.Verdict]? = { _ in nil }
    var canSpendPower: @MainActor () -> Bool = { AttentionJudge.canSpendPower }
    /// Opens a fresh chat with this request in the composer, never sent.
    var draft: @MainActor (_ request: String) async -> Void = { _ in }
    var show: @MainActor () async -> Void = {}
    /// The words of the person's open reminders.
    var reminders: @MainActor () async -> [String] = { [] }
    /// What Rick remembers about `query`, best first.
    var memory: @MainActor (_ query: String) async -> [String] = { _ in [] }
    /// Items Rick tracks as unfinished that name one of `words`.
    var openLoops: @MainActor (_ words: [String]) async -> [String] = { _ in [] }
    /// Texts the person sent in Messages since the last look, for the promise watcher.
    var texts: @MainActor (_ sent: [AttentionOutgoing]) async -> Void = { _ in }
}

/// Watches Mail, Messages and Calendar for what needs the person: a reply they owe, a meeting to prepare for, two meetings that overlap. It wakes for news (new rows, a calendar change) and at the
/// earliest time a matter comes due, with a slow heartbeat beside them, and with nothing new it does no work. It only ever offers: every action drafts or opens, and nothing is sent.
///
/// Each matter is told at most once per revision, through `ProactiveCenter`, which alone decides whether it is a pill, a line in "brief me" or nothing. A model judges a reply only when the person
/// chose one and the source may be read by it; otherwise the code's own score, capped below what a calm volume interrupts for, stands. No model is needed for a meeting.
@MainActor
final class AttentionEngine {
    static let draftAction = "draft", showAction = "show", doneAction = "done"
    static let heartbeat: TimeInterval = 15 * 60
    static let idle: TimeInterval = 3_600
    static let batch = 12
    static let replyCap = 3, prepCap = 6
    static let replyLifetime: TimeInterval = 3 * 86_400
    /// A conflict this far off is a line for "brief me"; nearer it is worth a pill.
    static let conflictFar: TimeInterval = 2 * 3_600
    static let relatedLimit = 5, relatedDays = 30, memoryLimit = 3
    private static let postponement: TimeInterval = 900

    private let center: ProactiveCenter
    private let store: AttentionStore
    private let personal: (any PersonalSearching)?
    private let meetings: (any MeetingSearching)?
    private let settings: @MainActor () -> RickSettings
    private let environment: AttentionEnvironment
    private let dailyJudgeCalls: Int
    /// The suggestion each told matter has on show, by matter key.
    private var shown: [String: String] = [:]
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private var woken = false
    private var watched: [Bool] = []
    private var calendarDirty = true
    private var calendarGranted = false
    private var lastCalendar = Date.distantPast
    private var lastJudged = Date.distantPast

    init(center: ProactiveCenter, store: AttentionStore, personal: (any PersonalSearching)?, meetings: (any MeetingSearching)? = nil, settings: @escaping @MainActor () -> RickSettings,
         environment: AttentionEnvironment = AttentionEnvironment(), dailyJudgeCalls: Int = AttentionJudge.dailyCalls) {
        self.center = center; self.store = store; self.personal = personal; self.meetings = meetings; self.settings = settings; self.environment = environment; self.dailyJudgeCalls = dailyJudgeCalls
    }

    // MARK: Running

    /// Starts watching. A second call does nothing.
    func start() {
        guard loop == nil else { return }
        watched = switches(settings())
        let notices = NotificationCenter.default
        observers = [
            notices.addObserver(forName: SourcesService.indexed, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.wake() } },
            notices.addObserver(forName: SourcesService.statusChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.calendarDirty = true; self?.wake() } },
            notices.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.calendarDirty = true; self?.wake() } },
            notices.addObserver(forName: ScreenAway.ended, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.wake() } }
        ]
        loop = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                woken = false
                await sleep(for: await pass())
            }
        }
    }

    func stop() {
        loop?.cancel(); loop = nil
        sleeper?.cancel(); sleeper = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        for id in shown.values { center.withdraw(id: id) }
        shown = [:]
    }

    private func switches(_ s: RickSettings) -> [Bool] { [s.proactive.enabled, s.proactive.attention, s.sources.isOn(.mail), s.sources.isOn(.messages)] }

    /// Looks again at once when a switch this engine reads changed: the next pass withdraws what it showed, or starts watching.
    func settingsChanged() {
        let now = switches(settings())
        guard now != watched else { return }
        watched = now
        wake()
    }

    /// Ends the current sleep, or skips the next, so the loop looks again.
    func wake() { woken = true; sleeper?.cancel() }

    private func sleep(for seconds: TimeInterval) async {
        guard !woken, !Task.isCancelled else { return }
        let nap = Task { _ = try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(seconds / 5)) }
        sleeper = nap
        await nap.value
    }

    // MARK: One pass

    /// Looks at what is new, tells what is due, and says how long to sleep. With every source off and no calendar it does nothing and sleeps long.
    /// Cost with nothing new: a cursor read per source and one indexed read for what is due.
    @discardableResult
    func pass() async -> TimeInterval {
        let s = settings(), now = environment.now()
        guard s.proactive.enabled, s.proactive.attention else { await reconcile(allowed: false); return Self.idle }
        guard !ScreenAway.isAway else { return Self.heartbeat }
        let (messages, mail) = (s.sources.isOn(.messages), s.sources.isOn(.mail))
        do {
            if messages {
                try await store.scan(.messages, now: now)
                let sent = try await store.outgoingTexts(now: now)
                if !sent.isEmpty { await environment.texts(sent) }
            }
            if mail { try await store.scan(.mail, now: now) }
            if calendarDirty || now.timeIntervalSince(lastCalendar) >= Self.heartbeat { await readCalendar(now) }
            guard messages || mail || calendarGranted else { await reconcile(allowed: true); return Self.idle }
            try await store.expire(now: now)
            try await deliver(try await store.due(now: now, limit: Self.batch), s, now)
            await reconcile(allowed: true)
            let next = try await store.nextCheck()
            let wait = next.map { max($0.timeIntervalSince(now), 30) } ?? Self.heartbeat
            return min(wait, Self.heartbeat * .random(in: 0.8...1.2))
        } catch {
            RickLog.error("Attention pass failed: \(error.localizedDescription)")
            return Self.heartbeat
        }
    }

    private func readCalendar(_ now: Date) async {
        (calendarDirty, lastCalendar) = (false, now)
        guard let events = await environment.events(now, now.addingTimeInterval(AttentionEngine.window)) else { calendarGranted = false; return }
        calendarGranted = true
        do { try await store.applyCalendar(events, now: now) } catch { RickLog.error("Attention could not read the calendar: \(error.localizedDescription)") }
    }

    /// The two days ahead that prep and conflicts look at.
    static let window: TimeInterval = 48 * 3_600

    // MARK: Judging and telling

    private func deliver(_ due: [AttentionMatter], _ s: RickSettings, _ now: Date) async throws {
        var ready: [AttentionMatter] = []
        var candidates: [AttentionMatter] = []
        for matter in due {
            guard enabled(matter.origin, s) else { try await store.postpone(matter.key, until: now.addingTimeInterval(Self.idle)); continue }
            guard try await store.stillOwed(matter) else { try await store.end(matter.key, as: .resolved); continue }
            if matter.state == .candidate { candidates.append(matter) } else if matter.state == .open { ready.append(matter) }
        }
        try await settle(candidates, s, now)
        let judged = try await store.matters(candidates.map(\.key)).filter { $0.state == .open }
        for matter in ready + judged where matter.notifiedRevision < matter.revision { try await tell(matter, s, now) }
    }

    private func enabled(_ origin: PersonalOrigin, _ s: RickSettings) -> Bool {
        switch origin {
        case .calendar: calendarGranted
        case .messages, .mail: s.sources.isOn(origin == .mail ? .mail : .messages)
        default: false
        }
    }

    /// Gives each candidate reply its verdict, or the code's own score. One model call at most, no sooner than `spacing` after the last, and at most `dailyJudgeCalls` a day.
    private func settle(_ candidates: [AttentionMatter], _ s: RickSettings, _ now: Date) async throws {
        guard !candidates.isEmpty else { return }
        func codeOnly(_ matters: [AttentionMatter]) async throws {
            for matter in matters { try await store.settle(matter.key, sig: nil, score: min(matter.score, AttentionStore.unjudgedCeiling), owed: true, now: now) }
        }
        guard let leaves = await environment.modelLeavesMac() else { return try await codeOnly(candidates) }
        let readable = s.sources.readable(leavesMac: leaves, askedFirst: false)
        let (mayRead, keep) = (candidates.filter { readable.contains($0.origin) }, candidates.filter { !readable.contains($0.origin) })
        try await codeOnly(keep)
        guard !mayRead.isEmpty else { return }
        let day = Int(environment.calendar.startOfDay(for: now).timeIntervalSince1970 / 86_400)
        guard environment.canSpendPower(), now.timeIntervalSince(lastJudged) >= AttentionJudge.spacing else {
            for matter in mayRead { try await store.postpone(matter.key, until: now.addingTimeInterval(max(AttentionJudge.spacing - now.timeIntervalSince(lastJudged), Self.postponement))) }
            return
        }
        guard try await store.judgeCalls(day: day) < dailyJudgeCalls else { return try await codeOnly(mayRead) }
        let batch = Array(mayRead.prefix(AttentionJudge.batch))
        try await codeOnly(Array(mayRead.dropFirst(AttentionJudge.batch)))
        let items = batch.enumerated().map { AttentionJudge.Item(number: $0 + 1, origin: $1.origin, sender: Self.label($1.title), age: Self.age($1.last, now), text: $1.summary) }
        guard let verdicts = await environment.judge(items) else { return try await codeOnly(batch) }
        lastJudged = now
        try await store.countJudgeCall(day: day)
        for (index, matter) in batch.enumerated() {
            guard let verdict = verdicts.first(where: { $0.number == index + 1 }) else { try await codeOnly([matter]); continue }
            try await store.settle(matter.key, sig: matter.evidenceSig, score: verdict.score, owed: verdict.needsReply && verdict.importance > 0, now: now)
        }
    }

    /// A display name, or "someone" for a bare number or address, so the model never reads a handle.
    static func label(_ name: String) -> String { name.contains("@") || name.filter(\.isNumber).count >= 6 ? "someone" : name }

    static func age(_ date: Date, _ now: Date) -> String { RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now) }

    private func tell(_ matter: AttentionMatter, _ s: RickSettings, _ now: Date) async throws {
        let day = environment.calendar.startOfDay(for: now)
        switch matter.kind {
        case .reply:
            guard try await store.toldCount(.reply, since: day) < Self.replyCap else {
                return try await store.postpone(matter.key, until: environment.calendar.date(byAdding: .day, value: 1, to: day) ?? now.addingTimeInterval(86_400))
            }
        case .prep:
            guard !s.proactive.isQuiet(at: now, calendar: environment.calendar) else { return try await store.postpone(matter.key, until: min(now.addingTimeInterval(Self.postponement), matter.due ?? .distantFuture)) }
            guard try await store.toldCount(.prep, since: day) < Self.prepCap else { try await store.end(matter.key, as: .expired); return }
        case .conflict: break
        }
        let suggestion = Self.suggestion(for: matter, now: now, card: matter.kind == .prep ? await prepCard(matter, s, now) : nil)
        if let old = shown[matter.key], old != suggestion.id { center.withdraw(id: old) }
        shown[matter.key] = suggestion.id
        center.submit(suggestion) { [weak self] action in await self?.perform(action, on: matter) }
        try await store.told(matter.key, revision: matter.revision, now: now)
    }

    /// Takes down what is no longer true: a matter that ended, was answered or was wiped, or everything when the switch is off.
    private func reconcile(allowed: Bool) async {
        guard !shown.isEmpty else { return }
        let live = allowed ? Set(((try? await store.matters(Array(shown.keys))) ?? []).filter { $0.state.isLive }.map(\.key)) : []
        for (key, id) in shown where !live.contains(key) { center.withdraw(id: id); shown[key] = nil }
    }

    // MARK: Suggestions

    static func suggestion(for matter: AttentionMatter, now: Date, card: SuggestionCard? = nil) -> Suggestion {
        let id = "attn.\(matter.key).\(matter.revision)", pattern = "attn:" + (matter.personKey ?? matter.ref)
        switch matter.kind {
        case .reply:
            let quote = PromiseWatcher.line(matter.summary, limit: 120)
            return Suggestion(id: id, kind: .attention, urgency: .normal, confidence: matter.score, title: String(localized: "\(matter.title) is waiting for a reply"),
                              detail: String(localized: "“\(quote)” · \(age(matter.last, now))"), expires: now.addingTimeInterval(replyLifetime), audience: .needsYou,
                              actions: [.init(id: draftAction, label: String(localized: "Draft reply"), role: .primary), .init(id: showAction, label: String(localized: "Show")), .init(id: doneAction, label: String(localized: "Done"))], pattern: pattern)
        case .prep:
            let start = matter.due ?? now, people = String(matter.summary.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            return Suggestion(id: id, kind: .meeting, urgency: .normal, confidence: matter.score, title: String(localized: "Prep: \(matter.title) at \(start.formatted(date: .omitted, time: .shortened))"),
                              detail: people.isEmpty ? nil : String(localized: "With \(people)"), expires: start, audience: .needsYou,
                              actions: [.init(id: showAction, label: String(localized: "Open"), role: .primary), .init(id: doneAction, label: String(localized: "Done"))], pattern: pattern, card: card)
        case .conflict:
            let start = matter.due ?? now, near = start.timeIntervalSince(now) <= conflictFar
            return Suggestion(id: id, kind: .attention, urgency: near ? .normal : .low, confidence: matter.score, title: String(localized: "\(matter.title) overlaps \(matter.summary)"),
                              detail: String(localized: "At \(start.formatted(.dateTime.weekday(.abbreviated).hour().minute()))"), expires: start, audience: near ? .needsYou : .fyi,
                              actions: [.init(id: showAction, label: String(localized: "Open"), role: .primary), .init(id: doneAction, label: String(localized: "Done"))], pattern: pattern)
        }
    }

    private func perform(_ action: String, on matter: AttentionMatter) async {
        switch action {
        case Self.draftAction: await environment.draft(Self.draftRequest(for: matter))
        case Self.showAction: await environment.show()
        case Self.doneAction:
            do { try await store.end(matter.key, as: .done) } catch { RickLog.error("Could not mark a matter done: \(error.localizedDescription)") }
            shown[matter.key] = nil
        default: break
        }
    }

    /// What the composer is filled with: who, what they said, and that nothing is sent. The words are the other person's, so they are quoted as data.
    static func draftRequest(for matter: AttentionMatter) -> String {
        let quote = PromiseWatcher.line(matter.summary, limit: 200)
        return matter.origin == .mail
            ? String(localized: "Draft a short reply to the email from \(matter.title) with the subject “\(quote)”. Do not send it.")
            : String(localized: "Draft a short reply to the text from \(matter.title) that says “\(quote)”. Do not send it.")
    }

    // MARK: Prep card

    /// Who is coming, the meeting's notes, mail and messages of the last month about them, the last meeting with them, what Rick remembers about them, unfinished items that name them, and open reminders that name them. Built here from what Rick already holds:
    /// nothing is asked of a model. At most `relatedLimit` rows a section, and an empty card is none.
    private func prepCard(_ matter: AttentionMatter, _ s: RickSettings, _ now: Date) async -> SuggestionCard? {
        let lines = matter.summary.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let people = (lines.first ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var sections: [SuggestionCard.Section] = []
        if !people.isEmpty { sections.append(.init(id: "who", title: String(localized: "With"), rows: [.init(id: "who", title: people.joined(separator: ", "), symbol: "person.2")])) }
        if lines.count > 1, !lines[1].isEmpty { sections.append(.init(id: "notes", title: String(localized: "Notes"), rows: [.init(id: "notes", title: PromiseWatcher.line(lines[1], limit: 160), symbol: "note.text")])) }
        let allowed = s.sources.readable(leavesMac: false, askedFirst: true)
        for (origin, symbol, title) in [(PersonalOrigin.mail, "envelope", String(localized: "Mail, last 30 days")), (.messages, "message", String(localized: "Messages, last 30 days"))] where allowed.contains(origin) {
            let rows = await related(origin, symbol: symbol, queries: people.prefix(3) + [matter.title], now: now)
            if !rows.isEmpty { sections.append(.init(id: origin.rawValue, title: title, rows: rows)) }
        }
        if let met = await lastMeeting(with: Array(people.prefix(2)), now: now) { sections.append(.init(id: "met", title: String(localized: "Last time"), rows: [met])) }
        let subjects = Array(people.prefix(3)) + [matter.title]
        let remembered = await environment.memory(subjects.joined(separator: " "))
        if !remembered.isEmpty { sections.append(.init(id: "memory", title: String(localized: "From memory"), rows: remembered.prefix(Self.memoryLimit).enumerated().map { .init(id: "memory\($0)", title: PromiseWatcher.line($1, limit: 120), symbol: "brain") })) }
        let loops = await environment.openLoops(subjects.flatMap { $0.split(separator: " ").map { $0.lowercased() }.filter { $0.count > 2 } })
        if !loops.isEmpty { sections.append(.init(id: "loops", title: String(localized: "Still open"), rows: loops.prefix(Self.relatedLimit).enumerated().map { .init(id: "loop\($0)", title: PromiseWatcher.line($1, limit: 120), symbol: "circle.dotted") })) }
        let names = people.compactMap { $0.split(separator: " ").first.map { $0.lowercased() } }
        let mentioning = names.isEmpty ? [] : await environment.reminders().filter { reminder in names.contains { reminder.lowercased().contains($0) } }
        if !mentioning.isEmpty {
            sections.append(.init(id: "reminders", title: String(localized: "Open reminders"), rows: mentioning.prefix(3).enumerated().map { .init(id: "reminder\($0)", title: PromiseWatcher.line($1, limit: 100), symbol: "bell") }))
        }
        return sections.isEmpty ? nil : SuggestionCard(sections: sections)
    }

    /// Hits for each query in the last `relatedDays` days, newest first, each shown once. One indexed read per query.
    private func related(_ origin: PersonalOrigin, symbol: String, queries: [String], now: Date) async -> [SuggestionCard.Row] {
        guard let personal else { return [] }
        var hits: [PersonalHit] = []
        for query in queries where !query.isEmpty {
            hits += (try? await personal.search(query, kinds: [.history], allowed: [origin], from: now.addingTimeInterval(-Double(Self.relatedDays) * 86_400), to: nil, limit: Self.relatedLimit)) ?? []
        }
        var seen = Set<String>()
        return hits.sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) }.filter { seen.insert($0.title + $0.detail).inserted }.prefix(Self.relatedLimit)
            .enumerated().map { .init(id: "\(origin.rawValue)\($0)", title: PromiseWatcher.line($1.title, limit: 100), detail: PromiseWatcher.line($1.detail, limit: 100), symbol: symbol) }
    }

    private func lastMeeting(with people: [String], now: Date) async -> SuggestionCard.Row? {
        guard let meetings else { return nil }
        var best: MeetingHit?
        for person in people where person.count > 2 {
            guard let hit = (try? await meetings.search(person, from: nil, to: now, limit: 1))?.first, hit.started < now, hit.started > best?.started ?? .distantPast else { continue }
            best = hit
        }
        return best.map { .init(id: "met", title: $0.title, detail: [$0.started.formatted(date: .abbreviated, time: .omitted), $0.summary.map { PromiseWatcher.line($0, limit: 100) }].compactMap { $0 }.joined(separator: ": "), symbol: "person.wave.2") }
    }
}

/// True while the screens sleep or the session is switched away. Background looks wait for it, and `ended` tells them to catch up once. Scheduler, reminders and waits do not read it.
@MainActor
enum ScreenAway {
    static let ended = Notification.Name("ScreenAway.ended")
    private static var asleep = false, resigned = false
    static var isAway: Bool { asleep || resigned }

    static func watch() -> [any NSObjectProtocol] {
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ change: @escaping @MainActor () -> Void) -> any NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let was = isAway
                    change()
                    if was, !isAway { NotificationCenter.default.post(name: ended, object: nil) }
                }
            }
        }
        return [on(NSWorkspace.screensDidSleepNotification) { asleep = true }, on(NSWorkspace.screensDidWakeNotification) { asleep = false },
                on(NSWorkspace.sessionDidResignActiveNotification) { resigned = true }, on(NSWorkspace.sessionDidBecomeActiveNotification) { resigned = false }]
    }
}
