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
    public init(database: RickDatabase, home: RickHome, interval: Duration = .seconds(10), timeZone: TimeZone = .current) {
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
    /// Idempotent: a folder that is already right costs one directory listing, one header read per chat and no writes.
    /// A chat's fingerprint is only recomputed from its messages when the chat was active in the last `recentChats` or its file is older than its
    /// newest message; every other chat is checked against its own header, so a launch reads O(R) messages for the R of recent chats
    /// instead of every message ever stored. Message content or status can change without moving a chat's newest-message time, so a quiet
    /// chat whose last write was missed heals the next time it changes. O(F) directory entries and O(S) header reads of one line each.
    /// If the database cannot be read, nothing is changed or deleted.
    public func reconcile() async {
        await Task(priority: .utility) { await self.reconcileFolder() }.value
    }

    private static let recentChats: TimeInterval = 3 * 24 * 3600

    private func reconcileFolder() async {
        let files = scan()
        let snapshot: (expected: [Segment], fingerprints: [String: String])
        do {
            snapshot = try await database.reader.read { [home, timeZone] db -> (expected: [Segment], fingerprints: [String: String]) in
                let expected = try Segment.fetchAll(db, sql: "SELECT * FROM segment WHERE EXISTS (SELECT 1 FROM message WHERE segment_id = segment.id AND active = 1)")
                var fingerprints: [String: String] = [:]
                for segment in expected where Self.mustVerify(segment, files: files, home: home, timeZone: timeZone) {
                    fingerprints.merge(try HistoryFile.fingerprints(db, segment: segment.id)) { $1 }
                }
                return (expected, fingerprints)
            }
        } catch {
            RickLog.error("Could not reconcile the history folder, leaving it as it is: \(error.localizedDescription)")
            return
        }
        index = files
        let wanted = Set(snapshot.expected.map(\.id))
        var stale = Set(files.keys.filter { !wanted.contains($0) })
        stale.formUnion(await staleChats(snapshot.expected, fingerprints: snapshot.fingerprints, files: files))
        for id in stale {
            written[id] = nil
            await enqueue(id).value
        }
    }

    private nonisolated static func mustVerify(_ segment: Segment, files: [String: [String]], home: RickHome, timeZone: TimeZone) -> Bool {
        let name = HistoryFile.name(for: segment, timeZone: timeZone)
        guard files[segment.id] == [name], segment.lastActivityAt.timeIntervalSinceNow < -recentChats,
              let written = try? home.history.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return true }
        return written < segment.lastActivityAt
    }

    @discardableResult
    private func enqueue(_ id: String) -> Task<Void, Never> {
        if let running = inflight[id] {
            dirty.insert(id)
            return running
        }
        // The mirror is a derived copy nobody waits on; `flush` awaits it, which lifts it to the caller's priority.
        let task = Task(priority: .utility) { await self.drain(id) }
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
            let result = try await write(id, replacing: known, previous: written[id])
            written[id] = result
            index?[id] = result.map { [$0.name] }
            if result == nil { lastWrite[id] = nil } else { writes += 1 }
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

    /// What one message row contributed to a written file: its change signature and the bytes of its line (0 when it was left out).
    private struct Line: Equatable, Sendable {
        let id: String
        let status: String
        let length: Int
        var bytes = 0
        func sameRow(_ other: Line) -> Bool { id == other.id && status == other.status && length == other.length }
    }

    /// The file this actor last wrote for a chat. While it still matches the file on disk and the leading rows, the body is copied
    /// from it and only the rows after the first changed one are rendered again.
    private struct Written: Sendable {
        let name: String
        let headerBytes: Int
        let lines: [Line]
        var size: Int { headerBytes + lines.reduce(0) { $0 + $1.bytes } }
    }

    private var written: [String: Written] = [:]

    /// Writes the chat's file and removes `known` files it replaces; deletes them all when the chat has no active messages.
    /// Returns the file name, or nil when there is none. Cost is O(M) cheap row signatures and a byte copy of the unchanged
    /// body, plus rendering only the changed tail, so a growing main thread does not decode and encode every message per save.
    @concurrent
    private nonisolated func write(_ id: String, replacing known: [String], previous: Written?) async throws -> Written? {
        let usable = previous.flatMap { Self.size(of: home.history.appendingPathComponent($0.name)) == $0.size ? $0 : nil }
        let rendered = try await database.reader.read { [home, timeZone] db -> (header: Data, name: String, lines: [Line], keep: Int, tail: Data)? in
            guard let segment = try Segment.fetchOne(db, key: id) else { return nil }
            let name = HistoryFile.name(for: segment, timeZone: timeZone)
            var current: [Line] = []
            var seqs: [Int] = [], totalLength = 0, weighted = 0
            let signatures = try Row.fetchCursor(db, sql: "SELECT id, status, length(content_json), seq FROM message WHERE segment_id = ? AND active = 1 ORDER BY seq", arguments: [id])
            while let row = try signatures.next() {
                let line = Line(id: row[0], status: row[1], length: row[2]), seq: Int = row[3]
                current.append(line); seqs.append(seq)
                totalLength += line.length
                weighted += (seq + 1) * (line.length * 8 + HistoryFile.statusWeight(line.status))
            }
            var keep = 0
            if let usable, usable.name == name, known == [name] {
                while keep < min(usable.lines.count, current.count), usable.lines[keep].sameRow(current[keep]) { keep += 1 }
            }
            var tail = Data()
            // A row that does not decode is logged and left out, so one damaged message cannot stop the rest of its chat from being mirrored.
            let rows = try Row.fetchCursor(db, MessageRecord.filter(Column("segment_id") == id && Column("active") == true && Column("seq") >= (keep < seqs.count ? seqs[keep] : Int.max)).order(Column("seq")))
            var index = 0
            index = keep
            while let row = try rows.next() {
                defer { index += 1 }
                if let record = MessageRecord.readable(row) {
                    let line = HistoryFile.message(record, home: home, timeZone: timeZone)
                    current[index].bytes = line.count
                    tail.append(line)
                }
            }
            for index in 0..<keep { current[index].bytes = usable?.lines[index].bytes ?? 0 }
            guard current.contains(where: { $0.bytes > 0 }) else { return nil }
            let fingerprint = "\(current.count):\(totalLength):\(weighted)"
            return (HistoryFile.header(segment, fingerprint: fingerprint, timeZone: timeZone), name, current, keep, tail)
        }
        guard let rendered else {
            for old in known { unlink(home.history.appendingPathComponent(old).path) }
            return nil
        }
        let url = home.history.appendingPathComponent(rendered.name)
        try FileManager.default.createDirectory(at: home.history, withIntermediateDirectories: true)
        let reused = usable.map { $0.lines[..<rendered.keep].reduce(0) { $0 + $1.bytes } } ?? 0
        try Self.replace(url, header: rendered.header, copying: reused, after: usable?.headerBytes ?? 0, tail: rendered.tail)
        let result = Written(name: rendered.name, headerBytes: rendered.header.count, lines: rendered.lines)
        // unlink never follows a symlink and refuses folders, unlike a recursive remove.
        for old in known where old != rendered.name { unlink(home.history.appendingPathComponent(old).path) }
        return result
    }

    private nonisolated static func size(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    }

    /// Chats whose files are missing, duplicated, misnamed, or whose header line (version and fingerprint included) differs from the database's.
    @concurrent
    private nonisolated func staleChats(_ expected: [Segment], fingerprints: [String: String], files: [String: [String]]) async -> [String] {
        expected.compactMap { segment in
            let name = HistoryFile.name(for: segment, timeZone: timeZone)
            let first = Self.firstLine(of: home.history.appendingPathComponent(name))
            // A chat that was not verified against its messages keeps the fingerprint its file already holds.
            let fingerprint = fingerprints[segment.id] ?? first.flatMap(HistoryFile.fingerprint(inHeader:)) ?? ""
            let header = String(decoding: HistoryFile.header(segment, fingerprint: fingerprint, timeZone: timeZone), as: UTF8.self)
            return files[segment.id] == [name] && first == header ? nil : segment.id
        }
    }

    static func replace(_ url: URL, with data: Data) throws {
        try replace(url, header: data, tail: Data())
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

    /// The new bytes go to a hidden temp file beside the target and are renamed over it, so a crash leaves the old file whole.
    /// The body is the `copying` bytes found `offset` bytes into the file being replaced, then `tail`.
    static func replace(_ url: URL, header: Data, copying: Int = 0, after offset: Int = 0, tail: Data) throws {
        let staged = try stage(header, beside: url)
        do {
            let handle = try FileHandle(forWritingTo: staged)
            defer { try? handle.close() }
            try handle.seekToEnd()
            if copying > 0 {
                let source = try FileHandle(forReadingFrom: url)
                defer { try? source.close() }
                try source.seek(toOffset: UInt64(offset))
                var left = copying
                while left > 0, let chunk = try source.read(upToCount: min(left, 1 << 20)), !chunk.isEmpty {
                    try handle.write(contentsOf: chunk)
                    left -= chunk.count
                }
                if left > 0 { throw CocoaError(.fileReadCorruptFile) }
            }
            try handle.write(contentsOf: tail)
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        guard rename(staged.path, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: staged)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: reason])
        }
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
