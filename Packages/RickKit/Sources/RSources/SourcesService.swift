import CoreLocation
import Foundation
import GRDB
import RHome
import Synchronization

/// Runs the personal sources: for each source that is on and due, reads what is new since its cursor into `sources.sqlite`. Nothing wakes while every source is off.
/// While any is on, one timer sleeps until the earliest job is due, and the history, Messages and Mail files are watched so a change schedules its pass a minute later
/// instead of a poll finding it. How soon a source may run again follows Low Power Mode and the thermal state (`SourcePacing`), so a hot Mac slows every source together.
/// Nothing is read for a source that is off, nothing runs unless the person turned it on, and nothing leaves the Mac.
public final class SourcesService: Sendable {
    private enum Job: CaseIterable {
        case browser, messages, mail, health, graph, style, retention

        /// Base minutes between passes, before `SourcePacing` stretches them.
        var minutes: Int {
            switch self {
            case .messages: 2
            case .browser, .mail: 10
            case .graph: 15
            case .health: 60
            case .style, .retention: 24 * 60
            }
        }

        var source: PersonalSource? { PersonalSource(rawValue: String(describing: self)) }

        /// Jobs whose input is a file that can be watched.
        var watchesFiles: Bool { self == .browser || self == .messages || self == .mail }
    }

    private struct Watch {
        var job: Job
        var source: DispatchSourceFileSystemObject
    }

    private struct State {
        var pass: Task<Void, Never>?
        var timer: DispatchSourceTimer?
        var watched: [String: Watch] = [:]
        /// When a watched file first changed after the job last ran.
        var dirty: [Job: Date] = [:]
        var closed = false
        var passing = false
        var lastRun: [Job: Date] = [:]
        var working: Set<PersonalSource> = []
        var failed: [PersonalSource: String] = [:]
        var finished: [PersonalSource: Date] = [:]
        var locating = false
        var healthAsked = false
        /// No pass starts before this: the first look at each source waits out the launch instead of competing with it.
        var notBefore = Date.distantPast
    }

    /// Posted when a source starts or ends a pass, is switched, or is wiped, so Settings shows its status without asking on a timer.
    public static let statusChanged = Notification.Name("RickSourcesStatusChanged")
    private static func announce() { NotificationCenter.default.post(name: statusChanged, object: nil) }
    /// Posted when a pass stored new Messages or Mail rows, so what watches them wakes for news and not on a timer.
    public static let indexed = Notification.Name("RickSourcesIndexed")

    /// After `start()`, passes wait this long, so reading Messages, Mail and the browser history does not compete with the launch and the first answer. Measured: no.
    static let settle: TimeInterval = 30
    /// A changed file waits this long for more changes before its pass: a message thread or a browsing burst writes many times in a row.
    static let debounce: TimeInterval = 60
    /// Minutes between passes of a watched job when no change arrives, which only catches what a watch missed.
    static let watchedFallback = 60
    /// A habit that was offered and not answered comes back no sooner than this.
    static let reoffer: TimeInterval = 21 * 86_400
    /// Ten weekdays, which the detector counts, reach back at most this far.
    static let habitLookback: TimeInterval = 15 * 86_400
    /// Entities asked about in Contacts per pass.
    static let contactsPerPass = 20
    /// The newest sent texts and sent-mail subjects the style job reads, and the fewest characters one must have to say anything about how the person writes.
    static let styleTexts = 60, styleSubjects = 30, styleShortest = 12

    let database: SourceDatabase
    let graph: PersonalGraph
    public let attention: AttentionStore
    private let environment: SourcesEnvironment
    let settings: @Sendable () -> RickSettings
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "rick.sources.watch", qos: .utility)
    private let visits: LocationVisits?

    /// `visits` is made on the main actor because CoreLocation delivers on the thread that created it.
    @MainActor
    public init(database: SourceDatabase, environment: SourcesEnvironment, settings: @escaping @Sendable () -> RickSettings) {
        self.database = database
        self.graph = PersonalGraph(database: database)
        self.attention = AttentionStore(database: database)
        self.environment = environment
        self.settings = settings
        visits = LocationVisits()
    }

    public static func open(directory: URL) async throws -> SourceDatabase { try await SourceDatabase.open(directory: directory) }

    // MARK: Lifecycle

    /// Arms the timer and the file watches for what is on. Does nothing after `shutdown()`.
    @MainActor
    public func start() {
        state.withLock { $0.notBefore = Date.now.addingTimeInterval(Self.settle) }
        reschedule(rewatch: true)
        applyLocation()
        Task.detached(priority: .utility) { [self] in
            let asked = (try? await database.cursor("health:asked")) != nil
            state.withLock { $0.healthAsked = asked }
        }
    }

    /// Settings changed: location watching follows its switch, and every source that is on is read again soon.
    @MainActor
    public func apply() {
        state.withLock { $0.lastRun = [:]; $0.dirty = [:]; $0.notBefore = .distantPast }
        applyLocation()
        reschedule(rewatch: true)
        kick()
        Self.announce()
    }

    /// Stops for good and closes the database, so the data folder can be erased with nothing writing into it. Safe to call twice.
    @MainActor
    public func shutdown() async {
        visits?.stop()
        let running = state.withLock { state -> Task<Void, Never>? in
            state.closed = true
            state.timer?.cancel()
            state.watched.values.forEach { $0.source.cancel() }
            (state.timer, state.watched, state.dirty) = (nil, [:], [:])
            return state.pass
        }
        running?.cancel()
        await running?.value
        try? await database.close()
    }

    @MainActor
    private func applyLocation() {
        let on = settings().sources.isOn(.location) && !state.withLock(\.closed)
        guard let visits else { return }
        guard on else {
            visits.stop()
            state.withLock { $0.locating = false }
            return
        }
        guard !state.withLock({ $0.locating }) else { return }
        state.withLock { $0.locating = true }
        visits.start { [self] visit in
            Task.detached(priority: .utility) { [self] in
                try? await database.record(visit)
                if settings().sources.graph, visit.departure == nil { await recordArrival(visit) }
                markFinished(.location)
            }
        }
    }

    private func recordArrival(_ visit: LocationVisits.Visit) async {
        let coordinates = visit.key.dropFirst("geo:".count)
        try? await graph.record([[Mention(kind: .place, key: visit.key, name: PersonalGraph.placeholder + String(coordinates), origin: .location, at: visit.arrival)]])
    }

    // MARK: Status

    public func status(_ source: PersonalSource) -> SourceStatus {
        guard settings().sources.isOn(source) else { return .off }
        switch source {
        case .browser:
            let histories = BrowserIndexer.histories()
            if histories.isEmpty { return .unavailable(String(localized: "No browser history was found on this Mac.")) }
            if !histories.contains(where: { SQLiteAccess.canRead($0.url) }) { return .needsPermission(.fullDisk) }
        case .messages:
            switch SQLiteAccess.access(MessagesIndexer.url) {
            case .readable: break
            case .needsPermission: return .needsPermission(.fullDisk)
            case .missing: return .unavailable(String(localized: "Messages has no conversations on this Mac."))
            }
        case .mail:
            let folder = URL.homeDirectory.appendingPathComponent("Library/Mail")
            guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil else {
                return FileManager.default.fileExists(atPath: folder.path) ? .needsPermission(.fullDisk) : .unavailable(String(localized: "Mail has no accounts on this Mac."))
            }
            if MailIndexer.index() == nil { return .unavailable(String(localized: "Mail has no mailbox index on this Mac.")) }
        case .location:
            guard CLLocationManager.locationServicesEnabled() else { return .unavailable(String(localized: "Location Services is off for this Mac.")) }
            if visits?.granted != true { return .needsPermission(.location) }
        case .health:
            if let reason = HealthIndexer.unavailableReason { return .unavailable(reason) }
            if !state.withLock(\.healthAsked) { return .needsPermission(.health) }
        }
        return state.withLock { state in
            if let failure = state.failed[source] { return .unavailable(failure) }
            return state.working.contains(source) ? .indexing : .ready(state.finished[source])
        }
    }

    /// Raises the system's own question for a permission Rick can ask for. Full Disk Access has no question: the settings row opens its pane.
    @MainActor
    public func requestPermission(_ permission: SourcePermission) async {
        switch permission {
        case .fullDisk: break
        case .location: visits?.requestPermission()
        case .health:
            do {
                try await HealthIndexer(database: database).requestAccess()
                state.withLock { $0.healthAsked = true }
            } catch { RickLog.error("Health access: \(error.localizedDescription)") }
            apply()
        }
    }

    private func markFinished(_ source: PersonalSource) {
        state.withLock { $0.finished[source] = .now; $0.failed[source] = nil }
    }

    // MARK: Passes

    private func enabled(_ job: Job, _ s: RickSettings) -> Bool {
        switch job {
        case .graph: s.sources.graph
        case .retention: s.sources.anyOn || s.sources.graph
        case .style: s.sources.writingStyle && (s.sources.isOn(.messages) || s.sources.isOn(.mail))
        default: job.source.map(s.sources.isOn) ?? false
        }
    }

    /// When `job` may next run: a watched file that changed waits out the debounce and the power-paced gap; otherwise the gap, or for a watched job the long fallback.
    private func next(_ job: Job, _ current: State, stride: Int) -> Date {
        let last = current.lastRun[job] ?? .distantPast
        let gap = Double(job.minutes * 60 * stride)
        if let since = current.dirty[job] { return max(since + Self.debounce, last + gap) }
        let watching = job.watchesFiles && current.watched.values.contains { $0.job == job }
        return last + (watching ? Double(Self.watchedFallback * 60 * stride) : gap)
    }

    private func kick() {
        state.withLock { current in
            guard !current.closed, current.pass == nil else { return }
            current.pass = Task.detached(priority: .utility) { [self] in
                await pass()
                state.withLock { $0.pass = nil }
                reschedule(rewatch: true)
            }
        }
    }

    /// One timer for the earliest job due, with leeway a tenth of the wait (30 s to 5 min) so the system can fold it into a wake it already has. Cancelled when nothing is on.
    /// `rewatch` also reopens the file watches, which a file replaced by its app leaves pointing at nothing.
    private func reschedule(rewatch: Bool) {
        let s = settings(), now = Date.now
        let on = Job.allCases.filter { enabled($0, s) }
        let files = rewatch ? watchedFiles(on) : [:]
        let stride = SourcePacing.stride()
        state.withLock { current in
            current.timer?.cancel()
            current.timer = nil
            if rewatch || on.isEmpty {
                current.watched.values.forEach { $0.source.cancel() }
                current.watched = [:]
            }
            guard !current.closed, !on.isEmpty else { return }
            for (path, job) in files { if let source = watch(path, job) { current.watched[path] = Watch(job: job, source: source) } }
            let due = max(on.map { next($0, current, stride: stride) }.min() ?? now, current.notBefore)
            let wait = max(due.timeIntervalSince(now), 1)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + wait, leeway: .seconds(Int(min(max(wait / 10, 30), 300))))
            timer.setEventHandler { [weak self] in self?.kick() }
            timer.resume()
            current.timer = timer
        }
    }

    /// The files of the sources that are on. Cheap existence checks and directory listings, once per pass.
    private func watchedFiles(_ on: [Job]) -> [String: Job] {
        var files: [String: Job] = [:]
        func add(_ url: URL, _ job: Job) { for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: url.path + suffix) { files[url.path + suffix] = job } }
        if on.contains(.browser) { BrowserIndexer.histories().forEach { add($0.url, .browser) } }
        if on.contains(.messages) { add(MessagesIndexer.url, .messages) }
        if on.contains(.mail), let index = MailIndexer.index() { add(index, .mail) }
        return files
    }

    /// A write to the file marks its job dirty and moves the timer. A file the process may not open is not watched, and its job keeps its paced polling.
    private func watch(_ path: String, _ job: Job) -> DispatchSourceFileSystemObject? {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // A message thread or a browsing burst writes many times in a row. Only the first write of a burst moves the timer: the pass is due `debounce` after it whatever follows.
            let first = state.withLock { current in
                guard current.dirty[job] == nil else { return false }
                current.dirty[job] = .now
                return true
            }
            if first { reschedule(rewatch: false) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func pass() async {
        let proceed = state.withLock { current -> Bool in
            guard !current.closed, !current.passing else { return false }
            current.passing = true
            return true
        }
        guard proceed else { return }
        defer { state.withLock { $0.passing = false } }
        let s = settings()
        let stride = SourcePacing.stride(), now = Date.now
        for job in Job.allCases {
            guard !Task.isCancelled else { return }
            guard enabled(job, s), state.withLock({ current in
                guard next(job, current, stride: stride) <= now else { return false }
                current.lastRun[job] = now
                current.dirty[job] = nil
                return true
            }) else { continue }
            await run(job, s)
        }
    }

    private func run(_ job: Job, _ s: RickSettings) async {
        let cutoff = Date.now.addingTimeInterval(-Double(s.sources.retentionDays) * 86_400)
        let redactor = Redactor()
        let feed = s.sources.graph ? graph : nil
        if let source = job.source { state.withLock { _ = $0.working.insert(source) }; Self.announce() }
        let span = Perf.begin(.sourcesPass, "source=\(job)")
        do {
            switch job {
            case .browser:
                try await BrowserIndexer(database: database, graph: feed, redactor: redactor).run(BrowserIndexer.histories(), since: cutoff)
                await resolveContacts()
            case .messages:
                guard SQLiteAccess.canRead(MessagesIndexer.url) else { break }
                if try await MessagesIndexer(database: database, graph: feed, redactor: redactor).run(since: cutoff) > 0 { NotificationCenter.default.post(name: Self.indexed, object: nil) }
                await resolveContacts()
            case .mail:
                guard let file = MailIndexer.index(), SQLiteAccess.canRead(file) else { break }
                if try await MailIndexer(database: database, graph: feed, redactor: redactor).run(index: file, since: cutoff) > 0 { NotificationCenter.default.post(name: Self.indexed, object: nil) }
                await resolveContacts()
            case .health:
                guard HealthIndexer.unavailableReason == nil, state.withLock(\.healthAsked) else { break }
                let first = try await database.cursor("health:last") == nil
                try await HealthIndexer(database: database).run(since: first ? cutoff : .now.addingTimeInterval(-Double(HealthIndexer.recentDays) * 86_400))
                try await database.setCursor("health:last", SourceDatabase.seconds(.now))
            case .graph:
                try await learnFromCalendarAndMeetings(retention: cutoff)
                await resolveContacts()
            case .style:
                guard let leavesMac = await environment.modelLeavesMac() else { break }
                let samples = try await Self.writingSamples(from: database, readable: s.sources.readable(leavesMac: leavesMac, askedFirst: false))
                if !samples.isEmpty { try await environment.learnWritingStyle(samples) }
            case .retention:
                try await database.purge(before: cutoff)
            }
            if let source = job.source { markFinished(source) }
        } catch is CancellationError {
        } catch {
            RickLog.error("Source \(job): \(error.localizedDescription)")
            if let source = job.source { state.withLock { $0.failed[source] = String(localized: "Rick could not read this source. It will try again.") } }
        }
        Perf.end(span, "source=\(job)")
        if let source = job.source { state.withLock { _ = $0.working.remove(source) }; Self.announce() }
    }

    // MARK: Graph feeds

    /// Calendar events with a place and meetings, each from where the last pass stopped. Every feed reads only what is new, O(new events + new meetings).
    private func learnFromCalendarAndMeetings(retention: Date) async throws {
        let now = Date.now
        let calendarFrom = try await database.cursor("calendar").map(SourceDatabase.date) ?? max(retention, now.addingTimeInterval(-30 * 86_400))
        var groups: [[Mention]] = []
        for event in await environment.events(calendarFrom, now) where event.start <= now && event.start >= calendarFrom && !event.location.isEmpty {
            let place = event.location.trimmingCharacters(in: .whitespacesAndNewlines)
            let nearby = try await database.writer.read { db in
                try String.fetchOne(db, sql: "SELECT place_key FROM visits WHERE start_ts < ? AND end_ts > ? ORDER BY min(end_ts, ?) - max(start_ts, ?) DESC LIMIT 1",
                                    arguments: [SourceDatabase.seconds(event.end), SourceDatabase.seconds(event.start), SourceDatabase.seconds(event.end), SourceDatabase.seconds(event.start)])
            }
            var group = [Mention(kind: .place, key: Identifier.name(place, kind: "place"), aliases: nearby.map { [$0] } ?? [], name: place, origin: .calendar, at: event.start)]
            if let topic = Self.topic(event.title) { group.append(Mention(kind: .topic, key: Identifier.name(topic, kind: "topic"), name: topic, origin: .calendar, at: event.start)) }
            groups.append(group)
        }
        let meetingsFrom = try await database.cursor("meetings").map(SourceDatabase.date) ?? max(retention, now.addingTimeInterval(-30 * 86_400))
        for meeting in await environment.meetings(meetingsFrom) {
            if let topic = Self.topic(meeting.title) { groups.append([Mention(kind: .topic, key: Identifier.name(topic, kind: "topic"), name: topic, origin: .meetings, at: meeting.start)]) }
        }
        try await graph.record(groups)
        try await database.writer.write { db in
            try SourceDatabase.setCursor(db, "calendar", SourceDatabase.seconds(now))
            try SourceDatabase.setCursor(db, "meetings", SourceDatabase.seconds(now))
        }
    }

    private static func topic(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (3...60).contains(trimmed.count) ? trimmed : nil
    }

    /// Asks Contacts about the people Rick has only a handle or a bare name for, a few a pass, and merges what it learns: one person under every number and address.
    private func resolveContacts() async {
        guard environment.contactsAllowed(), let pending = try? await graph.unresolved(limit: Self.contactsPerPass), !pending.isEmpty else { return }
        var groups: [[Mention]] = []
        for person in pending {
            guard let card = await environment.contact(person.name) else { continue }
            let aliases = (card.phones + card.emails).compactMap(Identifier.key) + [Identifier.name(card.name, kind: "person")]
            groups.append([Mention(kind: .person, key: person.key, aliases: aliases, name: card.name, origin: nil, at: .now, weight: 0)])
        }
        try? await graph.record(groups)
        try? await graph.markResolved(pending.map(\.id))
    }

    // MARK: Writing style

    /// The newest texts the person sent and subjects of what they sent in Mail, from the index and only for an origin `readable` allows, so a model off this Mac sees none without the person's say.
    /// O(rows scanned from the newest), which the limits keep to a few hundred.
    static func writingSamples(from database: SourceDatabase, readable: Set<PersonalOrigin>) async throws -> [WritingSample] {
        try await database.writer.read { db in
            var samples: [WritingSample] = []
            if readable.contains(.messages) {
                samples += try String.fetchAll(db, sql: "SELECT text FROM messages WHERE from_me = 1 AND length(text) >= ? ORDER BY ts DESC LIMIT ?", arguments: [Self.styleShortest, Self.styleTexts])
                    .map { WritingSample(origin: .messages, text: $0) }
            }
            if readable.contains(.mail) {
                samples += try String.fetchAll(db, sql: "SELECT subject FROM mail WHERE mailbox LIKE 'Sent%' AND length(subject) >= ? ORDER BY ts DESC LIMIT ?", arguments: [Self.styleShortest, Self.styleSubjects])
                    .map { WritingSample(origin: .mail, text: $0) }
            }
            return samples
        }
    }

    // MARK: Habits

    /// Habits found in the last three weeks of browser visits, minus the ones already offered, accepted or dismissed. Also keeps each one in the graph.
    public func habitCandidates(now: Date = .now, calendar: Calendar = .autoupdatingCurrent) async -> [Habit] {
        let s = settings()
        guard s.sources.habits else { return [] }
        var uses: [Use] = []
        if s.sources.isOn(.browser) { uses += (try? await siteUses(now: now)) ?? [] }
        let found = HabitDetector.detect(uses, now: now, calendar: calendar)
        if s.sources.graph {
            for habit in found.prefix(20) {
                let name = habit.label + " " + HabitDetector.sentence(habit, calendar: calendar)
                try? await graph.setHabit(key: "habit:" + habit.key, name: name, days: habit.days, origins: [.browser], at: now)
            }
        }
        let offers = (try? await habitOffers()) ?? [:]
        return found.filter { habit in
            guard let offer = offers[habit.key] else { return true }
            return offer.state == "offered" && now.timeIntervalSince(offer.at) > Self.reoffer
        }
    }

    public func markHabit(_ key: String, _ state: String) async {
        try? await database.writer.write { db in
            try db.execute(sql: "INSERT INTO habit_offers (key, state, at) VALUES (?, ?, ?) ON CONFLICT (key) DO UPDATE SET state = excluded.state, at = excluded.at",
                           arguments: [key, state, SourceDatabase.seconds(.now)])
        }
    }

    private func habitOffers() async throws -> [String: (state: String, at: Date)] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT key, state, at FROM habit_offers").reduce(into: [String: (state: String, at: Date)]()) { offers, row in
                if let (key, offer) = row.readable("habit offer", { (try $0.decode(forColumn: "key") as String, (try $0.decode(forColumn: "state") as String, SourceDatabase.date(try $0.decode(forColumn: "at")))) }) { offers[key] = offer }
            }
        }
    }

    /// First visit to each site on each day it had at least three visits. O(visits in three weeks), once a day.
    private func siteUses(now: Date) async throws -> [Use] {
        let since = SourceDatabase.seconds(now.addingTimeInterval(-Self.habitLookback))
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT host, min(ts) AS first FROM browser WHERE ts >= ? GROUP BY host, date(ts, 'unixepoch', 'localtime') HAVING count(*) >= 3
                """, arguments: [since]).compactMap { row in
                row.readable("site visit") { row in
                    let host: String = try row.decode(forColumn: "host")
                    return Use(key: "site:" + host, label: host, at: SourceDatabase.date(try row.decode(forColumn: "first")))
                }
            }
        }
    }

    // MARK: Deleting

    /// Deletes what one source indexed, and starts it over if it is still on.
    public func wipe(_ source: PersonalSource) async throws {
        try await database.wipe(source)
        state.withLock { $0.finished[source] = nil; $0.failed[source] = nil; $0.lastRun = [:] }
        Self.announce()
    }

    public func wipeAll() async throws {
        try await database.wipeAll()
        state.withLock { $0.finished = [:]; $0.failed = [:]; $0.lastRun = [:]; $0.healthAsked = false }
        Self.announce()
    }
}
