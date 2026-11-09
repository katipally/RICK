import Foundation
import GRDB
import RHome
import Testing
@testable import RTimeline

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

/// Animals on axis 0, vehicles on axis 1, anything else on axis 2, so "kitten" is near "cat" and far from "truck".
private let toyEmbedder = MemoryEmbedder(revision: "toy-r1") { text in
    var v: [Float] = [0, 0, 0.01]
    for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
        switch word {
        case "cat", "kitten", "dog": v[0] += 1
        case "car", "truck": v[1] += 1
        default: break
        }
    }
    return v
}

private struct Rig {
    let store: TimelineStore
    let directory: URL
    var database: TimelineDatabase { store.database }

    init(embedder: MemoryEmbedder? = toyEmbedder) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = TimelineStore(database: try .inMemory(), directory: directory, embedder: embedder)
    }

    func segment(_ app: String = "Safari", title: String = "Page", at time: Date = noon) async throws -> Int64 {
        try await store.openSegment(NewSegment(bundleID: "com.test.\(app.lowercased())", appName: app, windowTitle: title, url: "https://example.com", displayID: 1, start: time))
    }

    @discardableResult
    func frame(_ segment: Int64, text: String?, at time: Date, still: String? = nil) async throws -> Int64 {
        let day = TimelineStore.dayFolder(for: time)
        let path = still ?? "\(day)/\(Int(time.timeIntervalSince1970 * 1000)).heic"
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        return try await store.insertFrame(NewFrame(time: time, segmentID: segment, trigger: "test", text: text, textSource: .ax, width: 100, height: 50, still: path))
    }

    func count(_ table: String) async throws -> Int { try await database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 } }
    func ftsCount() async throws -> Int { try await database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM frames_fts WHERE frames_fts MATCH 'alpha'") ?? 0 } }
    func search(_ query: String, from: Date? = nil, to: Date? = nil, app: String? = nil) async throws -> TimelineSearchResult {
        try await store.search(query, from: from, to: to, app: app, limit: 8)
    }
}

@Test func theFilePoolIsIncrementalAndOwnerOnly() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString)", isDirectory: true)
    let database = try await TimelineDatabase.open(directory: directory)
    let mode = try await database.writer.read { try Int.fetchOne($0, sql: "PRAGMA auto_vacuum") }
    #expect(mode == 2)
    let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
    #expect(permissions == 0o700)
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".metadata_never_index").path))
    try await database.close()
}

@Test func theIndexFollowsInsertUpdateAndDelete() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    let id = try await rig.frame(segment, text: "alpha beta", at: noon)
    try await rig.frame(segment, text: nil, at: noon + 1)
    #expect(try await rig.ftsCount() == 1)
    try await rig.database.writer.write { try $0.execute(sql: "UPDATE frames SET text = 'gamma' WHERE id = ?", arguments: [id]) }
    #expect(try await rig.ftsCount() == 0)
    try await rig.database.writer.write { try $0.execute(sql: "UPDATE frames SET text = 'alpha again' WHERE id = ?", arguments: [id]) }
    #expect(try await rig.ftsCount() == 1)
    try await rig.database.writer.write { try $0.execute(sql: "DELETE FROM segments WHERE id = ?", arguments: [segment]) }
    #expect(try await rig.ftsCount() == 0)
    #expect(try await rig.count("frames") == 0)
}

@Test func aFrameStretchesItsSegmentAndNeedsAnImage() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    try await rig.frame(segment, text: "a", at: noon + 30)
    let end = try await rig.database.writer.read { try Int64.fetchOne($0, sql: "SELECT end_ts FROM segments WHERE id = ?", arguments: [segment]) }
    #expect(end == Int64((noon + 30).timeIntervalSince1970 * 1000))
    await #expect(throws: DatabaseError.self) {
        try await rig.database.writer.write { try $0.execute(sql: "INSERT INTO frames (ts, segment_id, trigger, width, height) VALUES (1, ?, 't', 1, 1)", arguments: [segment]) }
    }
}

@Test func fusionRewardsAgreementAndBreaksTiesTowardNewer() {
    #expect(TimelineStore.fuse(keyword: [1, 2, 3], meaning: [3, 4]) == [3, 1, 4, 2])
    #expect(TimelineStore.fuse(keyword: [5], meaning: [9]) == [9, 5])
    #expect(TimelineStore.fuse(keyword: [], meaning: []).isEmpty)
}

@Test func keywordSearchMarksTheMatchAndFiltersByTimeAndApp() async throws {
    let rig = try Rig(embedder: nil)
    let safari = try await rig.segment("Safari", at: noon)
    let notes = try await rig.segment("Notes", at: noon + 3600)
    try await rig.frame(safari, text: "the quarterly plan is due", at: noon)
    try await rig.frame(notes, text: "quarterly plan draft", at: noon + 3600)
    let all = try await rig.search("quarterly plan")
    #expect(all.keywordOnly && all.hits.count == 2)
    #expect(all.hits.allSatisfy { $0.snippet.contains("\u{1}quarterly\u{2}") })
    #expect(try await rig.search("quarterly", app: "notes").hits.map(\.app) == ["Notes"])
    #expect(try await rig.search("quarterly", app: "com.test.safari").hits.map(\.app) == ["Safari"])
    #expect(try await rig.search("quarterly", from: noon + 1800).hits.map(\.app) == ["Notes"])
    #expect(try await rig.search("quarterly", to: noon + 1800).hits.map(\.app) == ["Safari"])
    #expect(try await rig.search("nonexistent").hits.isEmpty)
}

@Test func anyWordIsTriedWhenAllWordsFindNothingAndOperatorsAreHarmless() async throws {
    let rig = try Rig(embedder: nil)
    let segment = try await rig.segment()
    try await rig.frame(segment, text: "invoice number 4417", at: noon)
    #expect(try await rig.search("find the invoice").hits.count == 1)
    #expect(try await rig.search("\"unbalanced OR (NEAR AND *").hits.isEmpty)
}

@Test func screenTextCannotForgeAHighlight() async throws {
    let rig = try Rig(embedder: nil)
    let segment = try await rig.segment()
    try await rig.frame(segment, text: "see \u{1}forged\u{2} apple", at: noon)
    let snippet = try await rig.search("apple").hits[0].snippet
    #expect(snippet.contains("\u{1}apple\u{2}") && !snippet.contains("forged\u{2}"))
}

@Test func aSegmentIsOneHitWhateverItsFrameCount() async throws {
    let rig = try Rig(embedder: nil)
    let segment = try await rig.segment()
    for n in 0..<5 { try await rig.frame(segment, text: "budget item \(n)", at: noon + Double(n)) }
    #expect(try await rig.search("budget").hits.count == 1)
}

@Test func meaningFindsWhatWordsMissAndAWrongRevisionIsIgnored() async throws {
    let rig = try Rig()
    let pets = try await rig.segment("Photos", at: noon)
    let cars = try await rig.segment("Safari", at: noon + 60)
    try await rig.frame(pets, text: "cat", at: noon)
    try await rig.frame(cars, text: "truck", at: noon + 60)
    for (id, digest) in [(pets, "cat on a sofa"), (cars, "truck on a road")] {
        try await rig.store.closeSegment(id, end: noon + 120, digest: digest)
        try await rig.store.setVector(segmentID: id, revision: "toy-r1", vector: toyEmbedder.unitVector(for: digest)!)
    }
    let found = try await rig.search("kitten")
    #expect(!found.keywordOnly && found.hits.map(\.app) == ["Photos"])
    try await rig.store.setVector(segmentID: pets, revision: "other", vector: toyEmbedder.unitVector(for: "cat")!)
    #expect(try await rig.search("kitten").hits.isEmpty)
    let missing = try await rig.store.segmentsMissingVector(revision: "toy-r1", limit: 10)
    #expect(missing.map(\.id) == [pets])
}

@Test func aShortQueryListsTheNewestAndGapsAreNeverReturned() async throws {
    let rig = try Rig(embedder: nil)
    let old = try await rig.segment("Old", at: noon)
    let new = try await rig.segment("New", at: noon + 100)
    let gap = try await rig.store.openSegment(.gap("locked", start: noon + 200))
    try await rig.frame(old, text: "x", at: noon)
    try await rig.frame(new, text: "y", at: noon + 100)
    #expect(try await rig.search("a").hits.map(\.app) == ["New", "Old"])
    #expect(try await rig.count("segments") == 3 && gap > 0)
    #expect(try await rig.search("a", app: "old").hits.map(\.app) == ["Old"])
}

@Test func aFrameKnowsItsTextItsPictureAndWhenThatIsGone() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    let first = try await rig.frame(segment, text: "hello", at: noon)
    let repeated = try await rig.frame(segment, text: nil, at: noon + 5)
    let frame = try #require(try await rig.store.frame(id: repeated))
    #expect(frame.text == "hello" && frame.app == "Safari" && frame.width == 100)
    guard case .still(let url) = frame.image else { Issue.record("expected a still"); return }
    try FileManager.default.removeItem(at: url)
    #expect(try await rig.store.frame(id: repeated)?.image == .missing)
    #expect(try await rig.store.frame(id: first) != nil)
    #expect(try await rig.store.frame(id: 9_999) == nil)
}

@Test func compactionPointsFramesAtTheChunkThenDeletesTheirStills() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    let a = try await rig.frame(segment, text: "a", at: noon)
    let b = try await rig.frame(segment, text: "b", at: noon + 10)
    try await rig.frame(segment, text: "c", at: noon + 4000)
    let pending = try await rig.store.pendingStills(olderThan: noon + 100, limit: 10)
    #expect(pending.map(\.frameID) == [a, b])
    let day = TimelineStore.dayFolder(for: noon)
    try Data("v".utf8).write(to: rig.directory.appendingPathComponent("\(day)/chunk-1.mp4"))
    let chunk = try await rig.store.commitChunk(NewChunk(path: "\(day)/chunk-1.mp4", start: noon, end: noon + 10, bytes: 1),
                                                frames: [ChunkedFrame(frameID: a, ordinal: 0, presentationMS: 0), ChunkedFrame(frameID: b, ordinal: 1, presentationMS: 10_000)])
    #expect(chunk > 0)
    #expect(try await rig.store.pendingStills(olderThan: noon + 100, limit: 10).isEmpty)
    for pendingStill in pending { #expect(!FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent(pendingStill.still).path)) }
    guard case .chunk(let url, let pts) = try await rig.store.frame(id: b)?.image else { Issue.record("expected a chunk"); return }
    #expect(url.lastPathComponent == "chunk-1.mp4" && pts == 10_000)
}

@Test func aFailedCommitKeepsEveryStill() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    let a = try await rig.frame(segment, text: "a", at: noon)
    let chunk = NewChunk(path: "same.mp4", start: noon, end: noon, bytes: 1)
    _ = try await rig.store.commitChunk(chunk, frames: [])
    await #expect(throws: DatabaseError.self) { _ = try await rig.store.commitChunk(chunk, frames: [ChunkedFrame(frameID: a, ordinal: 0, presentationMS: 0)]) }
    #expect(try await rig.store.pendingStills(olderThan: noon + 1, limit: 5).map(\.frameID) == [a])
}

@Test func orphanChunksAreRemovedAndStillsKept() async throws {
    let rig = try Rig()
    let segment = try await rig.segment()
    let a = try await rig.frame(segment, text: "a", at: noon)
    let day = rig.directory.appendingPathComponent(TimelineStore.dayFolder(for: noon))
    for name in ["live.mp4", "stray.mp4"] { try Data("v".utf8).write(to: day.appendingPathComponent(name)) }
    let day1 = TimelineStore.dayFolder(for: noon)
    _ = try await rig.store.commitChunk(NewChunk(path: "\(day1)/live.mp4", start: noon, end: noon, bytes: 1), frames: [ChunkedFrame(frameID: a, ordinal: 0, presentationMS: 0)])
    _ = try await rig.store.commitChunk(NewChunk(path: "\(day1)/empty.mp4", start: noon, end: noon, bytes: 1), frames: [])
    try Data("v".utf8).write(to: day.appendingPathComponent("empty.mp4"))
    #expect(try await rig.store.removeOrphanChunks() == 2)
    #expect(FileManager.default.fileExists(atPath: day.appendingPathComponent("live.mp4").path))
    #expect(!FileManager.default.fileExists(atPath: day.appendingPathComponent("stray.mp4").path))
    #expect(try await rig.count("chunks") == 1)
}

@Test func retentionRemovesRowsAndFilesInOrderAndIsIdempotent() async throws {
    let rig = try Rig()
    let now = noon + 20 * 86_400
    let oldSegment = try await rig.segment("Old", at: noon)
    let oldGap = try await rig.store.openSegment(.gap("paused", start: noon + 50))
    let newSegment = try await rig.segment("New", at: now - 3600)
    let oldFrame = try await rig.frame(oldSegment, text: "alpha", at: noon)
    let packed = try await rig.frame(oldSegment, text: "alpha packed", at: noon + 10)
    let keptFrame = try await rig.frame(newSegment, text: "alpha kept", at: now - 3600)
    let oldDay = rig.directory.appendingPathComponent(TimelineStore.dayFolder(for: noon))
    try Data("v".utf8).write(to: oldDay.appendingPathComponent("chunk.mp4"))
    _ = try await rig.store.commitChunk(NewChunk(path: "\(oldDay.lastPathComponent)/chunk.mp4", start: noon + 10, end: noon + 10, bytes: 1), frames: [ChunkedFrame(frameID: packed, ordinal: 0, presentationMS: 0)])
    let strayDay = rig.directory.appendingPathComponent("2020-01-01")
    try FileManager.default.createDirectory(at: strayDay, withIntermediateDirectories: true)
    try Data("o".utf8).write(to: strayDay.appendingPathComponent("orphan.heic"))
    let emptyDay = rig.directory.appendingPathComponent(TimelineStore.dayFolder(for: now - 86_400 * 2))
    try FileManager.default.createDirectory(at: emptyDay, withIntermediateDirectories: true)

    let report = try await rig.store.enforceRetention(days: 14, now: now)
    #expect(report == RetentionReport(frames: 2, segments: 2, chunks: 1))
    #expect(try await rig.count("frames") == 1)
    #expect(try await rig.count("segments") == 1)
    #expect(try await rig.count("chunks") == 0)
    #expect(try await rig.store.frame(id: oldFrame) == nil)
    #expect(try await rig.store.frame(id: keptFrame) != nil)
    #expect(try await rig.search("alpha").hits.map(\.frameID) == [keptFrame])
    let fm = FileManager.default
    #expect(!fm.fileExists(atPath: oldDay.path) && !fm.fileExists(atPath: strayDay.path) && !fm.fileExists(atPath: emptyDay.path))
    #expect(fm.fileExists(atPath: rig.directory.appendingPathComponent(TimelineStore.dayFolder(for: now - 3600)).path))
    #expect(oldGap > 0)
    #expect(try await rig.store.enforceRetention(days: 14, now: now) == RetentionReport())
    #expect(try await rig.store.enforceRetention(days: 0, now: now + 10 * 86_400).frames == 1)
}

@Test func aFolderNamedForAnOldDayStaysWhileARowNamesAFileInIt() async throws {
    let rig = try Rig()
    let now = Date()
    let segment = try await rig.segment("Now", at: now - 3600)
    let still = try await rig.frame(segment, text: "x", at: now - 3600, still: "2020-01-01/moved.heic")
    let packed = try await rig.frame(segment, text: "y", at: now - 1800, still: "2020-01-02/other.heic")
    let chunkFolder = rig.directory.appendingPathComponent("2020-01-02")
    try Data("v".utf8).write(to: chunkFolder.appendingPathComponent("chunk.mp4"))
    _ = try await rig.store.commitChunk(NewChunk(path: "2020-01-02/chunk.mp4", start: now, end: now, bytes: 1), frames: [ChunkedFrame(frameID: packed, ordinal: 0, presentationMS: 0)])
    let fresh = rig.directory.appendingPathComponent("2020-01-03")
    try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
    try Data("o".utf8).write(to: fresh.appendingPathComponent("just-captured.heic"))

    #expect(try await rig.store.enforceRetention(days: 14, now: now) == RetentionReport())
    let fm = FileManager.default
    #expect(fm.fileExists(atPath: rig.directory.appendingPathComponent("2020-01-01/moved.heic").path) && fm.fileExists(atPath: chunkFolder.appendingPathComponent("chunk.mp4").path))
    #expect(fm.fileExists(atPath: fresh.appendingPathComponent("just-captured.heic").path))
    #expect(try await rig.store.frame(id: still) != nil)
}

@Test func aChunkIsDeletedWithItsLastFrameEvenWhenItsEndIsRecent() async throws {
    let rig = try Rig()
    let now = noon + 20 * 86_400
    let segment = try await rig.segment("Old", at: noon)
    let old = try await rig.frame(segment, text: "a", at: noon)
    let day = TimelineStore.dayFolder(for: noon)
    try Data("v".utf8).write(to: rig.directory.appendingPathComponent("\(day)/c.mp4"))
    _ = try await rig.store.commitChunk(NewChunk(path: "\(day)/c.mp4", start: noon, end: now, bytes: 1), frames: [ChunkedFrame(frameID: old, ordinal: 0, presentationMS: 0)])
    #expect(try await rig.store.enforceRetention(days: 14, now: now).chunks == 1)
    #expect(!FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("\(day)/c.mp4").path))
}

@Test func closingTheDatabaseTwiceIsSafeAndLaterCallsThrow() async throws {
    let rig = try Rig()
    try await rig.database.close()
    try await rig.database.close()
    await #expect(throws: (any Error).self) { _ = try await rig.segment() }
}
