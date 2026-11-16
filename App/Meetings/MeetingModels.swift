@preconcurrency import AVFoundation
import Observation
import RChat
import RHome
import RMeetings
import RStore
import RTools

/// The meetings list, newest first, grown a page at a time.
@MainActor @Observable
final class MeetingsModel {
    private(set) var records: [MeetingRecord] = []
    private(set) var hasMore = false
    private(set) var loaded = false
    private let store: MeetingStore
    private static let page = 20

    init(store: MeetingStore) { self.store = store }

    /// Reads again what is shown, at least the first page, so a meeting that finished or a deleted one shows without losing the place in the list.
    func reload() async {
        let limit = max(records.count, Self.page)
        guard let found = try? await store.meetings(limit: limit) else { loaded = true; return }
        records = found
        hasMore = found.count == limit
        loaded = true
    }

    func more() async {
        guard hasMore, let oldest = records.last, let found = try? await store.meetings(limit: Self.page, before: oldest.started) else { return }
        let known = Set(records.map(\.id))
        records += found.filter { !known.contains($0.id) }
        hasMore = found.count == Self.page
    }
}

/// One meeting open on screen: its card, transcript and offers, and what the person does with them.
@MainActor @Observable
final class MeetingDetailModel {
    let id: String
    private(set) var record: MeetingRecord?
    private(set) var lines: [MeetingLine] = []
    private(set) var actionItems: [MeetingActionItem] = []
    private(set) var facts: [ProposedFact] = []
    private(set) var audio: [MeetingAudioFile] = []
    private(set) var loaded = false
    var query = ""
    let playback = MeetingPlayback()
    private let core: RickCore
    private let store: MeetingStore

    init(id: String, core: RickCore, store: MeetingStore) {
        self.id = id
        self.core = core
        self.store = store
    }

    /// The transcript lines that hold the search words. O(lines) per change of the words.
    var shownLines: [MeetingLine] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(words) }
    }

    var openActions: [MeetingActionItem] { actionItems.filter { $0.status == .open } }

    func load() async {
        record = try? await store.record(id: id)
        async let transcript = store.lines(meeting: id), offers = store.actionItems(meeting: id), proposals = store.facts(meeting: id), files = store.audioFiles(meeting: id)
        lines = (try? await transcript) ?? []
        actionItems = (try? await offers) ?? []
        facts = (try? await proposals) ?? []
        audio = (try? await files) ?? []
        loaded = true
    }

    func hasAudio(_ channel: MeetingChannel) -> Bool { audio.contains { $0.channel == channel } }

    func play(_ channel: MeetingChannel, from ms: Int = 0) {
        guard let record else { return }
        playback.play(channel, files: audio, folder: record.folder, from: ms)
    }

    func retry() async {
        await core.meetings?.service.retry(id)
        await load()
    }

    func delete() async throws {
        playback.stop()
        try await store.delete(id: id)
        record = nil
    }

    /// One approval covers all of `items`, as the tools do for one request; each reminder then goes in through the same store the Reminders tool uses.
    func addReminders(_ items: [MeetingActionItem]) async throws {
        guard !items.isEmpty, let title = record?.title else { return }
        let summary = items.count == 1 ? String(localized: "Add reminder “\(items[0].text)”") : String(localized: "Add \(items.count) reminders from the meeting “\(title)”")
        let authorization = try await core.approver.authorize(ApprovalRequest(tool: "reminders", action: "create", summary: summary, risk: .reversibleWrite, caller: "meetings"))
        do {
            for item in items {
                let added = try await core.toolSystem.events.addReminder(ReminderChange(title: item.text, due: Self.day(item.due), dueHasTime: false,
                                                                                     notes: String(localized: "From the meeting “\(title)”")))
                try await store.setActionItem(id: item.id, status: .reminderAdded, reminderID: added.id)
            }
            await core.approver.finish(authorization, error: nil, undo: nil)
        } catch {
            await core.approver.finish(authorization, error: error.localizedDescription, undo: nil)
            await load()
            throw error
        }
        await load()
    }

    /// Into Rick's own routines rather than Apple Reminders, so it needs no approval. Due when the item says, else tomorrow at 9:00, and the meeting is linked.
    func remindMe(_ items: [MeetingActionItem]) async throws {
        guard !items.isEmpty, let record else { return }
        let (now, calendar) = (Date(), Calendar.autoupdatingCurrent)
        let fallback = PromiseTime.when(in: "tomorrow", now: now, calendar: calendar) ?? now.addingTimeInterval(86_400)
        for item in items {
            let due = PromiseWatcher.moment(of: item, ended: record.ended, now: now, calendar: calendar) ?? fallback
            let added = try await core.routineStore.add(RoutineDraft(name: PromiseWatcher.line(item.text, limit: RoutineStore.maxTitle), prompt: String(localized: "From the meeting “\(record.title)”"),
                                                                     schedule: .once(max(due, now.addingTimeInterval(1))), action: .remind, meetingID: id), now: now)
            try await store.setActionItem(id: item.id, status: .reminderAdded, reminderID: added.id)
        }
        await load()
    }

    func dismiss(_ item: MeetingActionItem) async throws {
        try await store.setActionItem(id: item.id, status: .dismissed)
        await load()
    }

    /// Saved through the memory store with the words it rests on as the source, after the person approves this one fact.
    func remember(_ fact: ProposedFact) async throws {
        guard let memory = core.toolSystem.memory else { throw ChatError.unavailable(String(localized: "Memory isn’t available.")) }
        let authorization = try await core.approver.authorize(ApprovalRequest(tool: "memory", action: "save", summary: String(localized: "Remember: \(fact.fact)"), risk: .reversibleWrite, caller: "meetings"))
        do {
            try await memory.remember(fact.fact, source: fact.quote)
            try await store.setFact(id: fact.id, status: .saved)
            await core.approver.finish(authorization, error: nil, undo: nil)
        } catch {
            await core.approver.finish(authorization, error: error.localizedDescription, undo: nil)
            throw error
        }
        await load()
    }

    func dismiss(_ fact: ProposedFact) async throws {
        try await store.setFact(id: fact.id, status: .dismissed)
        await load()
    }

    /// A due date names a day, not a moment, so it is read in this Mac's time zone.
    static func day(_ iso: String?) -> Date? {
        iso.flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }
    }
}

/// Plays one channel of a meeting through its files in order, from the start or from a line. Stops at the end of the last file.
@MainActor @Observable
final class MeetingPlayback: NSObject, AVAudioPlayerDelegate {
    private(set) var channel: MeetingChannel?
    private(set) var failed = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var upcoming: [URL] = []

    func play(_ channel: MeetingChannel, files: [MeetingAudioFile], folder: URL, from ms: Int) {
        stop()
        let ordered = files.filter { $0.channel == channel }.sorted { $0.offsetMS < $1.offsetMS }
        let first = ordered.lastIndex { $0.offsetMS <= ms } ?? 0
        guard ordered.indices.contains(first) else { failed = true; return }
        // A stored name is a file in the meeting's folder, never a path.
        let urls = ordered[first...].map { folder.appendingPathComponent(URL(fileURLWithPath: $0.file).lastPathComponent) }
        upcoming = Array(urls.dropFirst())
        self.channel = channel
        failed = false
        if !start(urls[0], at: Double(max(ms - ordered[first].offsetMS, 0)) / 1000) { stop(); failed = true }
    }

    func stop() {
        player?.stop()
        player = nil
        upcoming = []
        channel = nil
    }

    private func start(_ url: URL, at seconds: TimeInterval) -> Bool {
        guard let next = try? AVAudioPlayer(contentsOf: url) else { return false }
        next.delegate = self
        next.currentTime = min(seconds, next.duration)
        guard next.play() else { return false }
        player = next
        return true
    }

    private func finished(_ id: ObjectIdentifier) {
        guard let player, ObjectIdentifier(player) == id else { return }
        while !upcoming.isEmpty { if start(upcoming.removeFirst(), at: 0) { return } }
        stop()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in self.finished(finished) }
    }
}
