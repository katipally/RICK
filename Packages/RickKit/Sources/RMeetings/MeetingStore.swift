import Foundation
import GRDB
import RHome
import RStore

/// Reads and writes `meetings.sqlite` and owns the meeting folders beside it. Every method is safe to call from any task; GRDB serializes the writes.
public final class MeetingStore: Sendable {
    let database: MeetingDatabase
    /// The folder `~/.rick/meetings`; each meeting keeps its audio in a folder named by its id.
    public let directory: URL

    public init(database: MeetingDatabase, directory: URL) {
        self.database = database
        self.directory = directory
    }

    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    static func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    /// The folder of meeting `id`, nil unless `id` is a UUID, so a stored or passed id can never point outside the meetings folder.
    func folder(_ id: String) -> URL? {
        UUID(uuidString: id) == nil ? nil : directory.appendingPathComponent(id, isDirectory: true)
    }

    private func record(_ row: Row) throws -> MeetingRecord {
        let id: String = try row.decode(forColumn: "id")
        let ended: Int64? = try row.decode(forColumn: "ended_at")
        return MeetingRecord(id: id, title: try row.decode(forColumn: "title"), bundleID: try row.decode(forColumn: "bundle_id"), eventID: try row.decode(forColumn: "event_id"), started: Self.date(try row.decode(forColumn: "started_at")),
                             ended: ended.map(Self.date), state: MeetingState(rawValue: try row.decode(forColumn: "state")) ?? .failed, stopReason: try row.decode(forColumn: "stop_reason"), summary: try row.decode(forColumn: "summary"),
                             note: try row.decode(forColumn: "note"), folder: directory.appendingPathComponent(id, isDirectory: true))
    }

    // MARK: Meetings

    /// Starts a meeting in the `recording` state: its owner-only folder first, then the row, so a row never points at a missing folder.
    public func create(_ meeting: NewMeeting) async throws -> MeetingRecord {
        let id = UUID().uuidString
        let folder = directory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try await database.writer.mappedWrite { db in
                try db.execute(sql: "INSERT INTO meetings (id, title, bundle_id, event_id, started_at, state) VALUES (?, ?, ?, ?, ?, 'recording')",
                               arguments: [id, meeting.title, meeting.bundleID, meeting.eventID, Self.millis(meeting.started)])
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error is DiskFullError ? DiskFullError(saving: "this meeting") : error
        }
        return MeetingRecord(id: id, title: meeting.title, bundleID: meeting.bundleID, eventID: meeting.eventID, started: meeting.started, ended: nil, state: .recording,
                             stopReason: nil, summary: nil, note: nil, folder: folder)
    }

    public func record(id: String) async throws -> MeetingRecord? {
        try await database.writer.read { [self] db in try Row.fetchOne(db, sql: "SELECT * FROM meetings WHERE id = ?", arguments: [id]).map(record) }
    }

    /// Newest first, at most `limit`; `before` pages back from the oldest start already shown. O(log M + limit) through `meetings_started`.
    public func meetings(limit: Int, before: Date? = nil) async throws -> [MeetingRecord] {
        let cutoff = before.map(Self.millis) ?? Int64.max
        return try await database.writer.read { [self] db in
            try Row.fetchAll(db, sql: "SELECT * FROM meetings WHERE started_at < ? ORDER BY started_at DESC LIMIT ?", arguments: [cutoff, max(limit, 1)]).compactMap { $0.readable("meeting", record) }
        }
    }

    /// Meetings a crash or a quit left unfinished, oldest first, for the next launch to finish.
    func unfinished() async throws -> [MeetingRecord] {
        try await database.writer.read { [self] db in
            try Row.fetchAll(db, sql: "SELECT * FROM meetings WHERE state IN ('recording', 'transcribing', 'summarizing') ORDER BY started_at", arguments: []).compactMap { $0.readable("meeting", record) }
        }
    }

    /// Closes the recording: the end time, why it ended, and `transcribing` as the next step.
    func finishRecording(id: String, ended: Date, reason: MeetingStopReason) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE meetings SET ended_at = ?, stop_reason = ?, state = 'transcribing' WHERE id = ?", arguments: [Self.millis(ended), reason.rawValue, id])
        }
    }

    func setState(id: String, _ state: MeetingState) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE meetings SET state = ? WHERE id = ?", arguments: [state.rawValue, id]) }
    }

    func setNote(id: String, _ note: String?) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE meetings SET note = ? WHERE id = ?", arguments: [note, id]) }
    }

    /// Stores the finished summary, its action items and memory offers, and marks the meeting `done`, in one transaction.
    func finish(id: String, summary: MeetingSummary) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE meetings SET summary = ?, state = 'done' WHERE id = ?", arguments: [summary.summary, id])
            try db.execute(sql: "DELETE FROM action_items WHERE meeting_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM proposed_facts WHERE meeting_id = ?", arguments: [id])
            for item in summary.actionItems {
                try db.execute(sql: "INSERT INTO action_items (meeting_id, text, owner, due) VALUES (?, ?, ?, ?)", arguments: [id, item.text, item.owner?.rawValue, item.due])
            }
            for fact in summary.facts {
                try db.execute(sql: "INSERT INTO proposed_facts (meeting_id, fact, quote) VALUES (?, ?, ?)", arguments: [id, fact.fact, fact.quote])
            }
        }
    }

    // MARK: Audio and transcript

    /// Records a file the recorder opened. Blocks, so only a dispatch queue may call it, never a task on the cooperative pool.
    func addAudioFileBlocking(meeting id: String, _ file: MeetingAudioFile) throws {
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO audio_files (meeting_id, channel, file, offset_ms, device) VALUES (?, ?, ?, ?, ?)", arguments: [id, file.channel.rawValue, file.file, file.offsetMS, file.device])
        }
    }

    public func audioFiles(meeting id: String) async throws -> [MeetingAudioFile] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM audio_files WHERE meeting_id = ? ORDER BY offset_ms, id", arguments: [id]).compactMap { row in
                row.readable("audio file") { row in
                    try MeetingChannel(rawValue: row.decode(forColumn: "channel")).map { MeetingAudioFile(channel: $0, file: try row.decode(forColumn: "file"), offsetMS: try row.decode(forColumn: "offset_ms"), device: try row.decode(forColumn: "device")) }
                }.flatMap { $0 }
            }
        }
    }

    /// Replaces the transcript, so transcribing a meeting again never doubles it. O(lines).
    func replaceLines(meeting id: String, _ lines: [MeetingLine]) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "DELETE FROM lines WHERE meeting_id = ?", arguments: [id])
            for line in lines {
                try db.execute(sql: "INSERT INTO lines (meeting_id, channel, start_ms, end_ms, text) VALUES (?, ?, ?, ?, ?)", arguments: [id, line.channel.rawValue, line.startMS, line.endMS, line.text])
            }
        }
    }

    /// The transcript in time order. O(log L + k) through `lines_meeting`.
    public func lines(meeting id: String) async throws -> [MeetingLine] {
        try await database.writer.read { db in try Self.lines(db, meeting: id) }
    }

    static func lines(_ db: Database, meeting id: String) throws -> [MeetingLine] {
        try Row.fetchAll(db, sql: "SELECT channel, start_ms, end_ms, text FROM lines WHERE meeting_id = ? ORDER BY start_ms, id", arguments: [id]).compactMap(line)
    }

    static func line(_ row: Row) -> MeetingLine? {
        row.readable("transcript line") { row in
            try MeetingChannel(rawValue: row.decode(forColumn: "channel")).map { MeetingLine(channel: $0, startMS: try row.decode(forColumn: "start_ms"), endMS: try row.decode(forColumn: "end_ms"), text: try row.decode(forColumn: "text")) }
        }.flatMap { $0 }
    }

    // MARK: Offers

    public func actionItems(meeting id: String) async throws -> [MeetingActionItem] {
        try await database.writer.read { db in try Self.actionItems(db, meeting: id) }
    }

    static func actionItems(_ db: Database, meeting id: String) throws -> [MeetingActionItem] {
        try Row.fetchAll(db, sql: "SELECT * FROM action_items WHERE meeting_id = ? ORDER BY id", arguments: [id]).compactMap { row in
            row.readable("action item") { row in
                MeetingActionItem(id: try row.decode(forColumn: "id"), text: try row.decode(forColumn: "text"), owner: (try row.decode(forColumn: "owner") as String?).flatMap(MeetingChannel.init), due: try row.decode(forColumn: "due"),
                                  status: MeetingActionItem.Status(rawValue: try row.decode(forColumn: "status")) ?? .open, reminderID: try row.decode(forColumn: "reminder_id"))
            }
        }
    }

    /// Notes an action item's outcome: `.reminderAdded` with the reminder's id once it is in Reminders, or `.dismissed`.
    public func setActionItem(id: Int64, status: MeetingActionItem.Status, reminderID: String? = nil) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "UPDATE action_items SET status = ?, reminder_id = ? WHERE id = ?", arguments: [status.rawValue, reminderID, id])
        }
    }

    public func facts(meeting id: String) async throws -> [ProposedFact] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM proposed_facts WHERE meeting_id = ? ORDER BY id", arguments: [id]).compactMap { row in
                row.readable("proposed fact") { row in
                    ProposedFact(id: try row.decode(forColumn: "id"), meetingID: try row.decode(forColumn: "meeting_id"), fact: try row.decode(forColumn: "fact"), quote: try row.decode(forColumn: "quote"),
                                 status: ProposedFact.Status(rawValue: try row.decode(forColumn: "status")) ?? .proposed)
                }
            }
        }
    }

    public func setFact(id: Int64, status: ProposedFact.Status) async throws {
        try await database.writer.mappedWrite { db in try db.execute(sql: "UPDATE proposed_facts SET status = ? WHERE id = ?", arguments: [status.rawValue, id]) }
    }

    // MARK: Deleting

    /// Deletes a meeting, its transcript, its offers and its audio folder. Lines go first and explicitly, so the search index drops them through its trigger.
    public func delete(id: String) async throws {
        try await database.writer.mappedWrite { db in
            try db.execute(sql: "DELETE FROM lines WHERE meeting_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM meetings WHERE id = ?", arguments: [id])
        }
        removeFolder(id)
    }

    /// Drops every meeting that started more than `days` (at least 1) ago, with its folder, then folders no row names that are older than the cutoff (a crash's leftovers).
    /// Files go after the commit, so a crash leaves files without rows, which the next sweep removes. Idempotent.
    /// O(log M + rows deleted) through `meetings_started`, plus O(M + folders) for the sweep. Returns how many meetings went.
    @discardableResult
    public func enforceRetention(days: Int, now: Date = Date()) async throws -> Int {
        let cutoffDate = now.addingTimeInterval(-Double(max(days, 1)) * 86_400), cutoff = Self.millis(cutoffDate)
        let (expired, live) = try await database.writer.write { db -> ([String], Set<String>) in
            let expired = try String.fetchAll(db, sql: "SELECT id FROM meetings WHERE started_at < ?", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM lines WHERE meeting_id IN (SELECT id FROM meetings WHERE started_at < ?)", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM meetings WHERE started_at < ?", arguments: [cutoff])
            return (expired, Set(try String.fetchAll(db, sql: "SELECT id FROM meetings")))
        }
        expired.forEach(removeFolder)
        let stray = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { url in
            guard UUID(uuidString: url.lastPathComponent) != nil, !live.contains(url.lastPathComponent) else { return false }
            return ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture) < cutoffDate
        }
        stray.forEach { try? FileManager.default.removeItem(at: $0) }
        return expired.count
    }

    private func removeFolder(_ id: String) {
        if let folder = folder(id) { try? FileManager.default.removeItem(at: folder) }
    }
}

extension Row {
    /// Maps a row, or logs and returns nil when it no longer decodes, so one bad row cannot fail a whole list.
    func readable<T>(_ what: String, _ map: (Row) throws -> T) -> T? {
        do { return try map(self) } catch { RickLog.error("Skipped unreadable meeting \(what): \(error.localizedDescription)"); return nil }
    }
}
