import Foundation
import GRDB
import RHome
import Synchronization

/// Reads and writes `timeline.sqlite` and owns the files beside it. Every method is safe to call from any task; GRDB serializes the writes.
public final class TimelineStore: Sendable {
    /// Characters of a segment's text kept as its digest, the input to its embedding.
    public static let digestLimit = 2_000

    /// Encode attempts a still gets before compaction leaves it as a still for good (retention still removes it).
    static let maxChunkAttempts = 3

    let database: TimelineDatabase
    /// The folder `~/.rick/timeline`; every stored path is relative to it.
    public let directory: URL
    let embedder: MemoryEmbedder?
    /// Site icons for the timeline, in `favicons` beside the stills. They go when retention or a deletion leaves no segment on their site.
    public let favicons: FaviconStore
    private let compacting = Mutex(false)

    /// `embedder` is nil when this Mac has no sentence model; search is then keyword only.
    public init(database: TimelineDatabase, directory: URL, embedder: MemoryEmbedder? = MemoryEmbedder.system(), favicons: FaviconStore? = nil) {
        self.database = database
        self.directory = directory
        self.embedder = embedder
        self.favicons = favicons ?? FaviconStore(directory: directory.appendingPathComponent("favicons", isDirectory: true))
    }

    /// The folder name for a capture time, local calendar day, such as `2026-11-05`. Only a label for grouping files: age is always judged from stored timestamps.
    public static func dayFolder(for date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }

    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    static func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    // MARK: Writing

    /// Starts a segment at `segment.start` and returns its id. It ends where its last frame is until `closeSegment` says otherwise.
    public func openSegment(_ segment: NewSegment) async throws -> Int64 {
        let start = Self.millis(segment.start)
        return try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO segments (kind, gap_reason, bundle_id, app_name, window_title, url, display_id, start_ts, end_ts)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [segment.kind.rawValue, segment.gapReason, segment.bundleID, segment.appName, segment.windowTitle, segment.url, segment.displayID, start, start])
            return db.lastInsertedRowID
        }
    }

    /// Ends a segment and stores the text it held, cut to `digestLimit`. Embedding it is the caller's next step (`setVector`).
    public func closeSegment(_ id: Int64, end: Date, digest: String) async throws {
        let end = Self.millis(end), digest = String(digest.prefix(Self.digestLimit))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE segments SET end_ts = max(end_ts, ?), digest = ? WHERE id = ?", arguments: [end, digest, id])
        }
    }

    /// Adds a frame and stretches its segment to cover it. The marker characters search uses are blanked in `text`, so screen text cannot forge a highlight.
    public func insertFrame(_ frame: NewFrame) async throws -> Int64 {
        let ts = Self.millis(frame.time)
        let text = frame.text.map { String($0.map { $0 == "\u{1}" || $0 == "\u{2}" ? " " : $0 }) }
        return try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO frames (ts, segment_id, trigger, text, text_source, width, height, still)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [ts, frame.segmentID, frame.trigger, text, frame.textSource.rawValue, frame.width, frame.height, frame.still])
            let id = db.lastInsertedRowID
            try db.execute(sql: "UPDATE segments SET end_ts = max(end_ts, ?) WHERE id = ?", arguments: [ts, frame.segmentID])
            return id
        }
    }

    /// Stores the unit vector of a segment's digest, replacing one from another model revision.
    public func setVector(segmentID: Int64, revision: String, vector: [Float]) async throws {
        let blob = vector.withUnsafeBufferPointer { Data(buffer: $0) }
        try await database.writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO segment_vectors (segment_id, revision, dim, vector) VALUES (?, ?, ?, ?)", arguments: [segmentID, revision, vector.count, blob])
        }
    }

    /// Closed segments with text or a caption and no vector of `revision`, newest first, each with the text to embed. A scan of all segments, so call it at launch or after a model change, not per capture.
    public func segmentsMissingVector(revision: String, limit: Int) async throws -> [(id: Int64, digest: String)] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.id, \(Self.embeddedText) AS text FROM segments s LEFT JOIN segment_vectors v ON v.segment_id = s.id AND v.revision = ?
                WHERE v.segment_id IS NULL AND (s.digest <> '' OR s.caption <> '') ORDER BY s.start_ts DESC LIMIT ?
                """, arguments: [revision, limit]).map { ($0["id"], $0["text"]) }
        }
    }

    // MARK: Compaction

    /// Runs `work` unless a compaction or orphan sweep is already running, then returns nil. One at a time, so a sweep never deletes the chunk file a compaction is still writing.
    func whenIdle<T: Sendable>(_ work: () async throws -> T) async rethrows -> T? {
        let free = compacting.withLock { busy in
            if busy { return false }
            busy = true
            return true
        }
        guard free else { return nil }
        defer { compacting.withLock { $0 = false } }
        return try await work()
    }

    func hasChunk(_ path: String) async throws -> Bool {
        try await database.writer.read { try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM chunks WHERE path = ?)", arguments: [path]) ?? false }
    }

    /// Counts one failed encode against each frame; at `maxChunkAttempts` `pendingStills` stops offering it. O(frames).
    func recordChunkFailure(_ frameIDs: [Int64]) async throws {
        try await database.writer.write { db in
            for id in frameIDs { try db.execute(sql: "UPDATE frames SET chunk_failures = chunk_failures + 1 WHERE id = ?", arguments: [id]) }
        }
    }

    /// Frames whose still is older than `cutoff` and not given up on, oldest first. O(log F + limit) through `frames_pending`.
    public func pendingStills(olderThan cutoff: Date, limit: Int) async throws -> [PendingStill] {
        let cutoff = Self.millis(cutoff)
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, ts, still, width, height FROM frames WHERE still IS NOT NULL AND ts < ? AND chunk_failures < ? ORDER BY ts LIMIT ?", arguments: [cutoff, Self.maxChunkAttempts, limit])
                .map { PendingStill(frameID: $0["id"], time: Self.date($0["ts"]), still: $0["still"], width: $0["width"], height: $0["height"]) }
        }
    }

    /// Records a finished chunk and points its frames into it in one transaction, then deletes their stills. A crash before the commit keeps every still.
    public func commitChunk(_ chunk: NewChunk, frames: [ChunkedFrame]) async throws -> Int64 {
        let start = Self.millis(chunk.start), end = Self.millis(chunk.end)
        let (chunkID, stills) = try await database.writer.write { db -> (Int64, [String]) in
            try db.execute(sql: "INSERT INTO chunks (path, start_ts, end_ts, frame_count, bytes) VALUES (?, ?, ?, ?, ?)", arguments: [chunk.path, start, end, frames.count, chunk.bytes])
            let chunkID = db.lastInsertedRowID
            var stills: [String] = []
            for frame in frames {
                if let still = try String.fetchOne(db, sql: "SELECT still FROM frames WHERE id = ?", arguments: [frame.frameID]) { stills.append(still) }
                try db.execute(sql: "UPDATE frames SET chunk_id = ?, ordinal = ?, pts_ms = ?, still = NULL WHERE id = ?", arguments: [chunkID, frame.ordinal, frame.presentationMS, frame.frameID])
            }
            return (chunkID, stills)
        }
        stills.forEach(remove)
        return chunkID
    }

    /// Removes chunk rows no frame points to and chunk files no row names, the leftovers of a crash during compaction. Stills are kept.
    /// Skipped (returns 0) while a compaction runs, whose unfinished file has no row yet.
    @discardableResult
    public func removeOrphanChunks() async throws -> Int {
        try await whenIdle(sweepOrphanChunks) ?? 0
    }

    private func sweepOrphanChunks() async throws -> Int {
        let (known, rowless) = try await database.writer.write { db -> (Set<String>, [String]) in
            let rowless = try String.fetchAll(db, sql: "SELECT path FROM chunks WHERE NOT EXISTS (SELECT 1 FROM frames WHERE chunk_id = chunks.id)")
            try db.execute(sql: "DELETE FROM chunks WHERE NOT EXISTS (SELECT 1 FROM frames WHERE chunk_id = chunks.id)")
            return (Set(try String.fetchAll(db, sql: "SELECT path FROM chunks")), rowless)
        }
        rowless.forEach(remove)
        var removed = rowless.count
        for day in dayFolders() {
            for file in (try? FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "mp4" {
                let relative = day.lastPathComponent + "/" + file.lastPathComponent
                if !known.contains(relative), (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
            }
        }
        return removed
    }

    // MARK: Retention

    /// Drops everything older than `days` (at least 1): frames, then digests, then segments with no frames left, then chunks no frame uses, then their files and day folders.
    /// Rows are judged by their stored UTC times, never by folder names, so a time zone change cannot make it delete early. A chunk goes when its last frame does,
    /// but while one frame of it is kept the whole chunk file stays, expired pixels included.
    /// Files go after the commit, so a crash leaves files without rows, which a later folder sweep removes. Idempotent.
    /// O(log F + rows deleted) through `frames_ts` and `segments_time`, plus O(C log F) to find chunks left without frames, O(pending stills + C) and O(day folders) for the sweep.
    @discardableResult
    public func enforceRetention(days: Int, now: Date = Date()) async throws -> RetentionReport {
        let cutoffDate = now.addingTimeInterval(-Double(max(days, 1)) * 86_400), cutoff = Self.millis(cutoffDate)
        let (report, files) = try await database.writer.write { db -> (RetentionReport, [String]) in
            var report = RetentionReport()
            var files = try String.fetchAll(db, sql: "SELECT still FROM frames WHERE ts < ? AND still IS NOT NULL", arguments: [cutoff])
            try db.execute(sql: "DELETE FROM frames WHERE ts < ?", arguments: [cutoff])
            report.frames = db.changesCount
            report.digests = try Self.dropExpiredDigests(db, cutoff: cutoff)
            try db.execute(sql: "DELETE FROM segments WHERE start_ts < ?1 AND end_ts < ?1 AND NOT EXISTS (SELECT 1 FROM frames WHERE segment_id = segments.id)", arguments: [cutoff])
            report.segments = db.changesCount
            let chunks = try Self.dropUnusedChunks(db)
            files += chunks
            report.chunks = chunks.count
            if report.segments > 0 { try db.execute(sql: "UPDATE segment_span SET span = (SELECT coalesce(max(end_ts - start_ts), 0) FROM segments)") }
            return (report, files)
        }
        files.forEach(remove)
        await sweepDayFolders(cutoff: cutoffDate, now: now)
        if report != RetentionReport() {
            try await reclaim()
            await pruneFavicons()
        }
        return report
    }

    /// Removes the chunk rows no frame points to and returns their files' paths. O(C log F).
    private static func dropUnusedChunks(_ db: Database) throws -> [String] {
        let unused = "NOT EXISTS (SELECT 1 FROM frames WHERE chunk_id = chunks.id)"
        let paths = try String.fetchAll(db, sql: "SELECT path FROM chunks WHERE " + unused)
        try db.execute(sql: "DELETE FROM chunks WHERE " + unused)
        return paths
    }

    private func reclaim() async throws {
        try await database.writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA incremental_vacuum") }
    }

    // MARK: Deletion

    /// Deletes what was captured from `interval.start` (included) to `interval.end` (excluded): the frames, their stills, the segments that held nothing else
    /// and the chunk files no frame uses any more. Gaps inside the range go too. A segment that also holds frames outside it stays, cut back to those frames and without its caption, which may describe what was deleted.
    /// Search follows through the FTS triggers. A chunk that still holds frames from outside the range keeps its file, deleted frames' pixels included.
    /// The caller should end the capture's open segments first (`TimelineService.delete(in:)` does). O(log F + frames deleted + segments in reach).
    @discardableResult
    public func delete(in interval: DateInterval) async throws -> RetentionReport {
        let (from, to) = (Self.millis(interval.start), Self.millis(interval.end))
        return try await purge { db, report in
            report.digests = try Self.dropDigests(db, from: from, to: to)
            let files = try String.fetchAll(db, sql: "SELECT still FROM frames WHERE ts >= ? AND ts < ? AND still IS NOT NULL", arguments: [from, to])
            try db.execute(sql: "DELETE FROM frames WHERE ts >= ? AND ts < ?", arguments: [from, to])
            report.frames = db.changesCount
            let reach = from - (try Self.longestSegment(db))
            try db.execute(sql: """
                DELETE FROM segments WHERE start_ts >= ?1 AND start_ts < ?3 AND end_ts >= ?2
                AND NOT EXISTS (SELECT 1 FROM frames WHERE segment_id = segments.id) AND (kind = 'normal' OR (start_ts >= ?2 AND end_ts < ?3))
                """, arguments: [reach, from, to])
            report.segments = db.changesCount
            try db.execute(sql: """
                UPDATE segments SET start_ts = (SELECT min(ts) FROM frames WHERE segment_id = segments.id), end_ts = (SELECT max(ts) FROM frames WHERE segment_id = segments.id), caption = NULL
                WHERE start_ts >= ?1 AND start_ts < ?3 AND end_ts >= ?2 AND kind = 'normal'
                """, arguments: [reach, from, to])
            return files
        }
    }

    /// Deletes one segment with its frames, stills and, once nothing uses them, chunk files. A gap has no frames. O(log F + frames of the segment).
    @discardableResult
    public func deleteSegment(_ id: Int64) async throws -> RetentionReport {
        try await purge { db, report in
            if let span = try Row.fetchOne(db, sql: "SELECT start_ts, end_ts FROM segments WHERE id = ? AND kind = 'normal'", arguments: [id]) {
                report.digests = try Self.dropDigests(db, from: span["start_ts"], to: (span["end_ts"] as Int64) + 1)
            }
            let files = try String.fetchAll(db, sql: "SELECT still FROM frames WHERE segment_id = ? AND still IS NOT NULL", arguments: [id])
            try db.execute(sql: "DELETE FROM frames WHERE segment_id = ?", arguments: [id])
            report.frames = db.changesCount
            try db.execute(sql: "DELETE FROM segments WHERE id = ?", arguments: [id])
            report.segments = db.changesCount
            return files
        }
    }

    /// Runs `work` in one transaction, which returns the stills it deleted; then drops unused chunks in the same transaction, deletes the files after the commit
    /// (a crash leaves files without rows, which the orphan sweep removes) and reclaims the space.
    private func purge(_ work: @escaping @Sendable (Database, inout RetentionReport) throws -> [String]) async throws -> RetentionReport {
        let (report, files) = try await database.writer.write { db -> (RetentionReport, [String]) in
            var report = RetentionReport()
            var files = try work(db, &report)
            let chunks = try Self.dropUnusedChunks(db)
            report.chunks = chunks.count
            files += chunks
            return (report, files)
        }
        files.forEach(remove)
        if report != RetentionReport() {
            try await reclaim()
            await pruneFavicons()
        }
        return report
    }

    /// Deletes the cached icons of sites no segment names any more. Reads every distinct address once, O(S), and only when icons are stored.
    private func pruneFavicons() async {
        guard !(await favicons.isEmpty), let addresses = try? await database.writer.read({ try String.fetchAll($0, sql: "SELECT DISTINCT url FROM segments WHERE url IS NOT NULL") }) else { return }
        await favicons.prune(keeping: Set(addresses.compactMap(FaviconPolicy.publicHost)))
    }

    /// The length in milliseconds of the longest segment ever stored, which a segment overlapping a range cannot exceed in how far before the range it starts.
    /// One row, kept by the `segments_span` trigger. O(1).
    static func longestSegment(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT span FROM segment_span") ?? 0
    }

    // MARK: Files

    /// The file a stored relative path names, nil for a path that would leave the timeline folder.
    func file(_ relative: String) -> URL? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        return relative.isEmpty || relative.hasPrefix("/") || parts.contains("..") ? nil : directory.appendingPathComponent(relative)
    }

    private func remove(_ relative: String) {
        if let url = file(relative) { try? FileManager.default.removeItem(at: url) }
    }

    private func dayFolders() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil }
    }

    /// A day folder goes only when no row names a file in it, and then only once everything in it is a day older than the cutoff (an empty one, a day old).
    /// Folder names are local days from whatever zone the Mac was in, so they say nothing about age; stray files from a crash are what this reclaims.
    private func sweepDayFolders(cutoff: Date, now: Date) async {
        guard let live = try? await database.writer.read({ db in
            Set(try String.fetchAll(db, sql: """
                SELECT substr(still, 1, instr(still, '/') - 1) FROM frames WHERE still IS NOT NULL
                UNION SELECT substr(path, 1, instr(path, '/') - 1) FROM chunks
                """))
        }) else { return }
        let stale = cutoff.addingTimeInterval(-86_400), emptyAge = now.addingTimeInterval(-86_400)
        for folder in dayFolders() where !live.contains(folder.lastPathComponent) {
            let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let dates = ([folder] + children).compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            guard let newest = dates.max() else { continue }
            if newest < stale || (children.isEmpty && newest < emptyAge) { try? FileManager.default.removeItem(at: folder) }
        }
    }
}
