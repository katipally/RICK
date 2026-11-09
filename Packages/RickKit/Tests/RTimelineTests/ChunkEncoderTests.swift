import AVFoundation
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import RTimeline

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private func writeHEIC(_ shade: CGFloat, to url: URL, width: Int, height: Int) throws {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(gray: shade, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    #expect(CGImageDestinationFinalize(destination))
}

@Test func stillsBecomeAPlayableChunkAndUnreadableOnesAreSetAside() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("encode-\(UUID().uuidString)", isDirectory: true)
    let store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil)
    let day = TimelineStore.dayFolder(for: noon)
    try FileManager.default.createDirectory(at: directory.appendingPathComponent(day), withIntermediateDirectories: true)
    let segment = try await store.openSegment(NewSegment(bundleID: "com.test.app", appName: "App", displayID: 1, start: noon))
    var ids: [Int64] = []
    for index in 0..<4 {
        let path = "\(day)/\(index).heic"
        if index != 2 { try writeHEIC(CGFloat(index) / 4, to: directory.appendingPathComponent(path), width: 320, height: 240) }
        ids.append(try await store.insertFrame(NewFrame(time: noon + Double(index) * 3, segmentID: segment, trigger: "t", text: nil, textSource: .none, width: 320, height: 240, still: path)))
    }
    var skip = Set<Int64>()
    let done = try await ChunkEncoder(store: store, cadence: .standard).compact(olderThan: noon + 3600, skip: &skip)
    #expect(done == 3 && skip == [ids[2]])

    let rows = try await store.database.writer.read { db in
        try Row.fetchAll(db, sql: "SELECT ordinal, pts_ms, still FROM frames ORDER BY id").map { (ordinal: $0["ordinal"] as Int?, pts: $0["pts_ms"] as Int?, still: $0["still"] as String?) }
    }
    #expect(rows.map(\.ordinal) == [0, 1, nil, 2] && rows.map(\.pts) == [0, 3000, nil, 9000])
    #expect(rows[0].still == nil && rows[2].still != nil)
    let (path, bytes, count) = try await store.database.writer.read { db -> (String, Int64, Int) in
        let row = try #require(try Row.fetchOne(db, sql: "SELECT path, bytes, frame_count FROM chunks"))
        return (row["path"], row["bytes"], row["frame_count"])
    }
    #expect(count == 3 && bytes > 0)
    let asset = AVURLAsset(url: directory.appendingPathComponent(path))
    #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    #expect(try await asset.load(.duration).seconds >= 9)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(day)/0.heic").path))

    let again = try await ChunkEncoder(store: store, cadence: .standard).compact(olderThan: noon + 3600, skip: &skip)
    #expect(again == 0)
}

private struct EncoderRig {
    let store: TimelineStore
    let directory: URL
    let segment: Int64

    init() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("encode-\(UUID().uuidString)", isDirectory: true)
        store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        segment = try await store.openSegment(NewSegment(bundleID: "com.test.app", appName: "App", displayID: 1, start: noon))
    }

    @discardableResult
    func still(_ name: String, folder: String = TimelineStore.dayFolder(for: noon), at time: Date = noon, width: Int = 320, height: Int = 240) async throws -> Int64 {
        let path = "\(folder)/\(name).heic"
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
        try writeHEIC(0.5, to: directory.appendingPathComponent(path), width: width, height: height)
        return try await store.insertFrame(NewFrame(time: time, segmentID: segment, trigger: "t", text: nil, textSource: .none, width: width, height: height, still: path))
    }

    func chunkPaths() async throws -> [String] { try await store.database.writer.read { try String.fetchAll($0, sql: "SELECT path FROM chunks ORDER BY path") } }
    func mp4Files() -> [String] {
        let days = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return days.flatMap { day in ((try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(day).path)) ?? []).filter { $0.hasSuffix(".mp4") }.map { "\(day)/\($0)" } }.sorted()
    }
    func compact(skip: inout Set<Int64>) async throws -> Int { try await ChunkEncoder(store: store, cadence: .standard).compact(olderThan: noon + 3600, skip: &skip) }
}

@Test func twoDisplaysStampedTheSameInstantGetTwoChunks() async throws {
    let rig = try await EncoderRig()
    try await rig.still("\(Int(noon.timeIntervalSince1970 * 1000))-1")
    try await rig.still("\(Int(noon.timeIntervalSince1970 * 1000))-2", width: 400, height: 300)
    var skip = Set<Int64>()
    #expect(try await rig.compact(skip: &skip) == 2)
    let paths = try await rig.chunkPaths()
    #expect(paths.count == 2 && Set(paths).count == 2 && rig.mp4Files() == paths)
    #expect(try await rig.store.pendingStills(olderThan: noon + 3600, limit: 10).isEmpty)
}

@Test func aCommittedChunkIsNeverOverwrittenByANewOneWithTheSameName() async throws {
    let rig = try await EncoderRig()
    let day = TimelineStore.dayFolder(for: noon)
    let first = try await rig.still("a")
    let taken = "\(day)/chunk-\(TimelineStore.millis(noon))-320x240.mp4"
    try Data("keep".utf8).write(to: rig.directory.appendingPathComponent(taken))
    _ = try await rig.store.commitChunk(NewChunk(path: taken, start: noon, end: noon, bytes: 4), frames: [ChunkedFrame(frameID: first, ordinal: 0, presentationMS: 0)])
    try await rig.still("b")
    var skip = Set<Int64>()
    #expect(try await rig.compact(skip: &skip) == 1)
    #expect(try Data(contentsOf: rig.directory.appendingPathComponent(taken)) == Data("keep".utf8))
    #expect(try await rig.chunkPaths().count == 2)
}

@Test func aFailingGroupIsSetAsideForGoodAndTheOthersStillCompactWithOddSizesMadeEven() async throws {
    let rig = try await EncoderRig()
    let blocked = TimelineStore.dayFolder(for: noon)
    let stuck = try await rig.still("x", folder: blocked)
    let fine = try await rig.still("y", folder: "2026-01-01", at: noon + 60, width: 321, height: 241)
    let folder = rig.directory.appendingPathComponent(blocked)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

    var skip = Set<Int64>()
    #expect(try await rig.compact(skip: &skip) == 1)
    #expect(skip.contains(stuck) && !skip.contains(fine))
    let path = try #require(try await rig.chunkPaths().first)
    #expect(path.hasPrefix("2026-01-01/"))
    let track = try #require(try await AVURLAsset(url: rig.directory.appendingPathComponent(path)).loadTracks(withMediaType: .video).first)
    let size = try await track.load(.naturalSize)
    #expect(size.width == 320 && size.height == 240)

    for _ in 0..<5 { var fresh = Set<Int64>(); _ = try await rig.compact(skip: &fresh) }
    let attempts = try await rig.store.database.writer.read { try Int.fetchOne($0, sql: "SELECT chunk_failures FROM frames WHERE id = ?", arguments: [stuck]) }
    #expect(attempts == TimelineStore.maxChunkAttempts)
    #expect(try await rig.store.pendingStills(olderThan: noon + 3600, limit: 10).isEmpty)
    #expect(rig.mp4Files() == [path])
}

@Test func aStillWhoseFileIsGoneIsOfferedOnlyAFewTimesAcrossRuns() async throws {
    let rig = try await EncoderRig()
    let gone = try await rig.still("gone")
    try FileManager.default.removeItem(at: rig.directory.appendingPathComponent("\(TimelineStore.dayFolder(for: noon))/gone.heic"))
    for _ in 0..<5 { var fresh = Set<Int64>(); _ = try await rig.compact(skip: &fresh) }
    let attempts = try await rig.store.database.writer.read { try Int.fetchOne($0, sql: "SELECT chunk_failures FROM frames WHERE id = ?", arguments: [gone]) }
    #expect(attempts == TimelineStore.maxChunkAttempts)
    #expect(try await rig.store.pendingStills(olderThan: noon + 3600, limit: 10).isEmpty)
}

@Test func cancellingCompactionLeavesNoPartialChunkAndNoRows() async throws {
    let rig = try await EncoderRig()
    for index in 0..<40 { try await rig.still("s\(index)", at: noon + Double(index), width: 640, height: 400) }
    let task = Task { () -> Int in
        var skip = Set<Int64>()
        return try await rig.compact(skip: &skip)
    }
    try await Task.sleep(for: .milliseconds(150))
    task.cancel()
    let finished = try? await task.value
    if finished == nil {
        #expect(rig.mp4Files().isEmpty)
        #expect(try await rig.chunkPaths().isEmpty)
        #expect(try await rig.store.pendingStills(olderThan: noon + 3600, limit: 100).count == 40)
    } else {
        #expect(try await rig.chunkPaths() == rig.mp4Files())
    }

    let cancelled = Task { () -> Int in
        var skip = Set<Int64>()
        return try await rig.compact(skip: &skip)
    }
    cancelled.cancel()
    _ = try? await cancelled.value
    #expect(try await rig.chunkPaths() == rig.mp4Files())
}
