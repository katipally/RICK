import Foundation
import GRDB
import RHome

/// Keeps `~/.rick/history` a readable JSONL copy of the database, one file per chat. The database stays the source of truth
/// and these files are never read back (except one header line, to spot a stale file). The header carries a content
/// fingerprint computed by SQLite, so a stale file is spotted without reading its messages.
///
/// Every change funnels into `changed(_:)`. A sync re-reads the chat from the database instead of applying the change, so a
/// late, repeated or reordered call can never write an older state. One chat is synced at a time, and calls that arrive meanwhile
/// collapse into one more pass. A sync costs O(M) for the M active messages of that chat, whatever else exists.
public actor HistoryMirror {
    private let database: RickDatabase
    private let home: RickHome
    private let timeZone: TimeZone
    private let interval: Duration
    /// Segment id to the names of its files in the folder, read once and then kept current by this actor.
    private var index: [String: [String]]?
    private var inflight: [String: Task<Void, Never>] = [:]
    private var dirty: Set<String> = []
    private var scheduled: [String: Task<Void, Never>] = [:]
    private var lastWrite: [String: ContinuousClock.Instant] = [:]
    private var reportedForeign: Set<String> = []
    private(set) var writes = 0

    /// `interval` is the least time between two partial-save writes of one chat.
    public init(database: RickDatabase, home: RickHome, interval: Duration = .seconds(2), timeZone: TimeZone = .current) {
        self.database = database
        self.home = home
        self.interval = interval
        self.timeZone = timeZone
    }

    /// A chat changed. A `partial` change (a reply still streaming) writes at most once per `interval`; any other change writes at once.
    public func changed(_ segmentID: String, partial: Bool = false) {
        guard partial else {
            scheduled.removeValue(forKey: segmentID)?.cancel()
            enqueue(segmentID)
            return
        }
        guard scheduled[segmentID] == nil else { return }
        let wait = lastWrite[segmentID].map { interval - ($0.duration(to: .now)) } ?? .zero
        if wait <= .zero { enqueue(segmentID); return }
        scheduled[segmentID] = Task {
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            self.fire(segmentID)
        }
    }

    /// Returns once every change reported so far, including partial ones still waiting out their interval, is on disk, or
    /// after `timeout`, whichever comes first, so quitting can never hang on a stuck disk. With no new changes arriving, the
    /// work is at most two passes per pending chat, each O(M) for that chat's M messages.
    public func flush(timeout: Duration = .seconds(3)) async {
        for (id, timer) in scheduled {
            timer.cancel()
            enqueue(id)
        }
        scheduled = [:]
        let (finished, signal) = AsyncStream.makeStream(of: Void.self)
        Task { await self.idle(); signal.yield() }
        let deadline = Task { try? await Task.sleep(for: timeout); signal.yield() }
        for await _ in finished { break }
        deadline.cancel()
    }

    private func idle() async {
        while let task = inflight.values.first { await task.value }
    }

    /// Brings the folder in line with the database: missing, stale or renamed files are rewritten, duplicates collapse to one,
    /// and files of chats that no longer exist are deleted. Files that are not named like ours are never touched.
    /// `force` rewrites every chat, for when message content changed without the header noticing. Idempotent: a folder that
    /// is already right costs one directory listing, one grouped fingerprint query, one header read per chat, and no writes:
    /// O(F) directory entries and O(S) header reads of one line each, plus one SQLite scan over the M active messages
    /// that decodes nothing. If the database cannot be read, nothing is changed or deleted.
    public func reconcile(force: Bool = false) async {
        let files = scan()
        let snapshot: (expected: [Segment], fingerprints: [String: String])
        do {
            snapshot = try await database.reader.read { db in
                (try Segment.fetchAll(db, sql: "SELECT * FROM segment WHERE EXISTS (SELECT 1 FROM message WHERE segment_id = segment.id AND active = 1)"),
                 try HistoryFile.fingerprints(db))
            }
        } catch {
            RickLog.error("Could not reconcile the history folder, leaving it as it is: \(error.localizedDescription)")
            return
        }
        index = files
        let wanted = Set(snapshot.expected.map(\.id))
        var stale = Set(files.keys.filter { !wanted.contains($0) })
        stale.formUnion(await staleChats(snapshot.expected, fingerprints: snapshot.fingerprints, files: files, force: force))
        for id in stale { await enqueue(id).value }
    }

    @discardableResult
    private func enqueue(_ id: String) -> Task<Void, Never> {
        if let running = inflight[id] {
            dirty.insert(id)
            return running
        }
        let task = Task { await self.drain(id) }
        inflight[id] = task
        return task
    }

    private func fire(_ id: String) {
        if scheduled.removeValue(forKey: id) != nil { enqueue(id) }
    }

    private func drain(_ id: String) async {
        repeat {
            dirty.remove(id)
            lastWrite[id] = .now
            await sync(id)
        } while dirty.contains(id)
        inflight[id] = nil
    }

    private func sync(_ id: String) async {
        let known = (index ?? scanAndKeep())[id] ?? []
        do {
            let written = try await write(id, replacing: known)
            index?[id] = written.map { [$0] }
            if written == nil { lastWrite[id] = nil } else { writes += 1 }
        } catch {
            RickLog.error("Could not update the history file of chat \(id): \(error.localizedDescription)")
        }
    }

    private func scanAndKeep() -> [String: [String]] {
        let files = scan()
        index = files
        return files
    }

    /// Regular files named like ours, by segment id. Symlinks, folders and other files are left alone and named in the log once per launch.
    private func scan() -> [String: [String]] {
        var files: [String: [String]] = [:]
        for url in (try? FileManager.default.contentsOfDirectory(at: home.history, includingPropertiesForKeys: [.isRegularFileKey])) ?? [] {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true, let id = HistoryFile.segmentID(inFileName: name) {
                files[id, default: []].append(name)
            } else if reportedForeign.insert(name).inserted {
                RickLog.info("Leaving \(home.relativePath(url)) alone: it is not a Rick history file")
            }
        }
        return files
    }

    /// Writes the chat's file and removes `known` files it replaces; deletes them all when the chat has no active messages.
    /// Returns the file name, or nil when there is none.
    @concurrent
    private nonisolated func write(_ id: String, replacing known: [String]) async throws -> String? {
        let rendered = try await database.reader.read { [home, timeZone] db -> (name: String, data: Data)? in
            guard let segment = try Segment.fetchOne(db, key: id) else { return nil }
            let messages = try MessageRecord.filter(Column("segment_id") == id && Column("active") == true).order(Column("seq")).fetchCursor(db)
            guard let first = try messages.next(), let fingerprint = try HistoryFile.fingerprints(db, segment: id)[id] else { return nil }
            var data = HistoryFile.header(segment, fingerprint: fingerprint, timeZone: timeZone)
            data.append(HistoryFile.message(first, home: home, timeZone: timeZone))
            while let record = try messages.next() { data.append(HistoryFile.message(record, home: home, timeZone: timeZone)) }
            return (HistoryFile.name(for: segment, timeZone: timeZone), data)
        }
        let name = rendered?.name
        if let rendered {
            try FileManager.default.createDirectory(at: home.history, withIntermediateDirectories: true)
            try Self.replace(home.history.appendingPathComponent(rendered.name), with: rendered.data)
        }
        // unlink never follows a symlink and refuses folders, unlike a recursive remove.
        for old in known where old != name { unlink(home.history.appendingPathComponent(old).path) }
        return name
    }

    /// Chats whose files are missing, duplicated, misnamed, or whose header line (version and fingerprint included) differs from the database's.
    @concurrent
    private nonisolated func staleChats(_ expected: [Segment], fingerprints: [String: String], files: [String: [String]], force: Bool) async -> [String] {
        expected.compactMap { segment in
            let name = HistoryFile.name(for: segment, timeZone: timeZone)
            let header = String(decoding: HistoryFile.header(segment, fingerprint: fingerprints[segment.id] ?? "", timeZone: timeZone), as: UTF8.self)
            return !force && files[segment.id] == [name] && Self.firstLine(of: home.history.appendingPathComponent(name)) == header ? nil : segment.id
        }
    }

    /// The new bytes go to a hidden temp file beside the target and are renamed over it, so a crash leaves the old file whole.
    static func replace(_ url: URL, with data: Data) throws {
        let staged = try stage(data, beside: url)
        guard rename(staged.path, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: staged)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }

    static func stage(_ data: Data, beside url: URL) throws -> URL {
        let staged = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: staged.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: staged)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return staged
    }

    private static func firstLine(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var line = Data()
        while let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
            if let end = chunk.firstIndex(of: UInt8(ascii: "\n")) { return String(decoding: line + chunk[...end], as: UTF8.self) }
            line.append(chunk)
            if line.count > 1_000_000 { return nil }
        }
        return nil
    }
}
