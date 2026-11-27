import Foundation
import RChat
import RHome

public struct UndoEntry: Codable, Sendable, Equatable, Identifiable {
    /// What puts things back. Sends, shell commands and anything outward have no recipe, so they have no entry: the audit log marks them `none`.
    public enum Recipe: Codable, Sendable, Equatable {
        /// `backup` true: the prior bytes are in the journal. False: the file was new, so undo trashes it.
        case restoreFile(path: String, backup: Bool)
        case moveBack(from: String, to: String)
        case untrash(original: String, trashed: String)
        case removeEvent(id: String), revertEvent(EventItem), recreateEvent(EventItem)
        case removeReminder(id: String), revertReminder(ReminderItem), recreateReminder(ReminderItem)
        case restoreClipboard(String)
        case revertMemory(entry: String)
        /// A reminder, follow-up or routine the `schedule` tool added.
        case cancelScheduled(id: String)
    }
    public let id: String
    public let at: Date
    public let tool: String
    public let summary: String
    public let recipe: Recipe
    public var undoneAt: Date?
}

public enum UndoError: LocalizedError, Equatable {
    case unknown(String), alreadyUndone(String), missingBackup(String), conflict(String), tooLarge(Int), unavailable(String)
    public var errorDescription: String? {
        switch self {
        case .unknown(let id): "No undo entry has the id \(id). Sends, shell commands and other outward actions cannot be undone."
        case .alreadyUndone(let id): "\(id) was already undone."
        case .missingBackup(let id): "The saved copy for \(id) was removed to make room, so it cannot be restored."
        case .conflict(let why): why
        case .tooLarge(let bytes): "This file is \(bytes) bytes, over what the undo journal keeps, so replacing it cannot be undone."
        case .unavailable(let what): "\(what) is not available here."
        }
    }
}

/// What `UndoJournal.undo` puts a change back through. A change whose target is nil throws `UndoError.unavailable`.
public struct UndoTargets: Sendable {
    public var workspace: (any Workspacing)?
    public var events: (any EventStoring)?
    public var pasteboard: (any Pasteboarding)?
    public var memory: MemoryStore?
    public var cancelScheduled: (@Sendable (String) async throws -> String?)?

    public init(workspace: (any Workspacing)? = nil, events: (any EventStoring)? = nil, pasteboard: (any Pasteboarding)? = nil, memory: MemoryStore? = nil, cancelScheduled: (@Sendable (String) async throws -> String?)? = nil) {
        self.workspace = workspace; self.events = events; self.pasteboard = pasteboard; self.memory = memory; self.cancelScheduled = cancelScheduled
    }
}

/// Prior state under `~/.rick/undo`: one `<id>.json` per change and, for overwritten files, the old bytes in `<id>.bin`.
/// Writes at most `maxEntries` entries and `maxBytes` of file copies; the oldest go first, and so does anything older than `maxAge` once one is set.
/// An entry always leaves with its file copy. Ids sort by time.
public actor UndoJournal {
    public static let defaultMaxFileBytes = 20 * 1024 * 1024
    private let directory: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private var maxAge: TimeInterval?
    /// Ids sort by time, so two entries in one millisecond must still order the way they were recorded.
    private var lastStamp = 0
    /// Entries being reversed, because the reversal suspends and a second undo of the same id would otherwise start before the first marked it done.
    private var undoing = Set<String>()
    public nonisolated let maxFileBytes: Int

    public init(directory: URL, maxEntries: Int = 500, maxBytes: Int = 256 * 1024 * 1024, maxFileBytes: Int = defaultMaxFileBytes) {
        self.directory = directory; self.maxEntries = max(maxEntries, 1); self.maxBytes = max(maxBytes, 1); self.maxFileBytes = maxFileBytes
    }

    /// Writes the entry, copying `backup` beside it first. Throws, leaving nothing behind, when the copy or the write fails (disk full included),
    /// and callers then skip the change. O(E) for eviction over E kept entries.
    public func record(tool: String, summary: String, _ recipe: UndoEntry.Recipe, backup: URL? = nil) throws -> UndoEntry {
        let entry = UndoEntry(id: newID(), at: .now, tool: tool, summary: String(summary.prefix(300)), recipe: recipe)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            if let backup {
                let size = (try? backup.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= maxFileBytes else { throw UndoError.tooLarge(size) }
                try FileManager.default.copyItem(at: backup, to: blob(entry.id))
            }
            try write(entry)
        } catch {
            try? FileManager.default.removeItem(at: blob(entry.id))
            throw error
        }
        evict(keeping: entry.id)
        return entry
    }

    /// Drops entries older than `age` now and after every later `record`. Nil keeps entries until the count or size limit pushes them out.
    public func setMaxAge(_ age: TimeInterval?) {
        maxAge = age.map { max($0, 0) }
        evict(keeping: nil)
    }

    /// Newest first. Entries that no longer decode are skipped.
    public func entries(limit: Int = 50) -> [UndoEntry] {
        ids().reversed().prefix(max(limit, 0)).compactMap { entry($0) }
    }

    public func entry(_ id: String) -> UndoEntry? {
        guard let data = try? Data(contentsOf: json(id)) else { return nil }
        return try? Self.decoder.decode(UndoEntry.self, from: data)
    }

    private static func need<T>(_ target: T?, _ what: String) throws -> T {
        guard let target else { throw UndoError.unavailable(what) }
        return target
    }

    /// Reverses one change using the real stores in `system`, and marks it done. A second call throws `alreadyUndone`.
    @discardableResult
    public func undo(_ id: String, using system: UndoTargets) async throws -> String {
        guard var entry = entry(id) else { throw UndoError.unknown(id) }
        guard entry.undoneAt == nil, undoing.insert(id).inserted else { throw UndoError.alreadyUndone(id) }
        defer { undoing.remove(id) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
        let message: String
        switch entry.recipe {
        case .restoreFile(let path, let backup):
            let url = URL(fileURLWithPath: path)
            if backup {
                guard let data = try? Data(contentsOf: blob(id)) else { throw UndoError.missingBackup(id) }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                message = "Restored the previous contents of \(path)."
            } else {
                guard exists(path) else { throw UndoError.conflict("\(path) is already gone.") }
                _ = try await Self.need(system.workspace, "Files").trash([url])
                message = "Moved \(path) to the Trash."
            }
        case .moveBack(let from, let to):
            guard exists(to), !exists(from) else { throw UndoError.conflict("Cannot move \(to) back: it is missing, or \(from) is taken.") }
            try FileManager.default.moveItem(atPath: to, toPath: from)
            message = "Moved \(to) back to \(from)."
        case .untrash(let original, let trashed):
            guard exists(trashed), !exists(original) else { throw UndoError.conflict("Cannot restore \(original): it is no longer in the Trash, or the name is taken.") }
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: original).deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: trashed, toPath: original)
            message = "Restored \(original) from the Trash."
        case .removeEvent(let id): try await Self.need(system.events, "Calendar").removeEvent(id: id); message = "Removed the event."
        case .revertEvent(let item): _ = try await Self.need(system.events, "Calendar").editEvent(id: item.id, EventChange(title: item.title, start: item.start, end: item.end, allDay: item.allDay, location: item.location, notes: item.notes, calendar: item.calendar.nonEmpty)); message = "Restored the event “\(item.title)”."
        case .recreateEvent(let item): _ = try await Self.need(system.events, "Calendar").addEvent(EventChange(title: item.title, start: item.start, end: item.end, allDay: item.allDay, location: item.location, notes: item.notes, calendar: item.calendar.nonEmpty)); message = "Recreated the event “\(item.title)”."
        case .removeReminder(let id): try await Self.need(system.events, "Reminders").removeReminder(id: id); message = "Removed the reminder."
        case .revertReminder(let item): _ = try await Self.need(system.events, "Reminders").editReminder(id: item.id, Self.change(item)); message = "Restored the reminder “\(item.title)”."
        case .recreateReminder(let item): _ = try await Self.need(system.events, "Reminders").addReminder(Self.change(item)); message = "Recreated the reminder “\(item.title)”."
        case .restoreClipboard(let text): try Self.need(system.pasteboard, "The clipboard").write(text); message = "Restored the clipboard."
        case .revertMemory(let journalEntry):
            guard let memory = system.memory else { throw UndoError.unavailable("Memory") }
            try await memory.undo(journalEntry)
            message = "Reverted the memory change."
        case .cancelScheduled(let scheduled):
            guard let cancel = system.cancelScheduled else { throw UndoError.unavailable("Scheduling") }
            message = try await cancel(scheduled).map { "Cancelled “\($0)”." } ?? "It was already gone."
        }
        entry.undoneAt = .now
        try write(entry)
        return message
    }

    private static func change(_ item: ReminderItem) -> ReminderChange {
        ReminderChange(title: item.title, due: item.due, dueHasTime: item.dueHasTime, done: item.done, notes: item.notes, list: item.list.nonEmpty, repeats: item.repeats)
    }

    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    private static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
    private func json(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }
    private func blob(_ id: String) -> URL { directory.appendingPathComponent(id + ".bin") }
    private func write(_ entry: UndoEntry) throws { try Self.encoder.encode(entry).write(to: json(entry.id), options: .atomic) }

    /// Time-ordered and short enough to type: base 36 milliseconds, then two random characters for ties across processes.
    private func newID() -> String {
        lastStamp = max(Int(Date.now.timeIntervalSince1970 * 1000), lastStamp + 1)
        let time = String(lastStamp, radix: 36)
        return "u_" + String(repeating: "0", count: max(9 - time.count, 0)) + time + String(Int.random(in: 36..<1296), radix: 36)
    }

    /// The moment `newID` stamped; an id that does not parse reads as now, so it is never aged out by mistake.
    private static func date(of id: String) -> Date {
        let stamp = id.dropFirst(2).dropLast(2)
        return Int(stamp, radix: 36).map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? .now
    }

    /// Ids oldest first, from the files present. O(E log E).
    private func ids() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && $0.hasPrefix("u_") }.map { String($0.dropLast(5)) }.sorted()
    }

    private func evict(keeping newest: String?) {
        var ids = ids()
        var sizes = Dictionary(uniqueKeysWithValues: ids.map { ($0, ((try? FileManager.default.attributesOfItem(atPath: blob($0).path))?[.size] as? Int) ?? 0) })
        var total = sizes.values.reduce(0, +)
        let cutoff = maxAge.map { Date.now.addingTimeInterval(-$0) }
        while let oldest = ids.first, oldest != newest, (ids.count > 1 && (ids.count > maxEntries || total > maxBytes)) || cutoff.map({ Self.date(of: oldest) < $0 }) == true {
            ids.removeFirst()
            total -= sizes.removeValue(forKey: oldest) ?? 0
            try? FileManager.default.removeItem(at: json(oldest)); try? FileManager.default.removeItem(at: blob(oldest))
        }
        for orphan in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where orphan.hasSuffix(".bin") && !ids.contains(String(orphan.dropLast(4))) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(orphan))
        }
    }
}
