import CoreGraphics
import Foundation
import GRDB
import RComputer
import RHome
import Synchronization
import Testing
@testable import RTimeline

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

/// Sources for a service that must never capture: every read is empty and the clock is fixed.
private func idleSources(now: Date) -> CaptureSources {
    CaptureSources(
        now: { now }, hasPermissions: { false }, frontApp: { nil }, displays: { [] }, display: { _ in nil }, topWindow: { _ in nil },
        read: { _ in nil }, still: { _, _, _, _, _, _ in throw ScreenCaptureError.permission }, probe: { _, _, _, _ in throw ScreenCaptureError.permission }, ocr: { _ in "" })
}

private func poll(_ condition: () async throws -> Bool) async throws -> Bool {
    for _ in 0..<100 {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(50))
    }
    return false
}

@Test func retentionRunsWhileTimeTravelIsOffAndShutdownStopsItForGood() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)", isDirectory: true)
    let store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil)
    let day = TimelineStore.dayFolder(for: noon)
    let still = directory.appendingPathComponent("\(day)/old.heic")
    try FileManager.default.createDirectory(at: still.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: still.path, contents: Data("x".utf8))
    let segment = try await store.openSegment(NewSegment(bundleID: "com.test.app", appName: "App", displayID: 1, start: noon))
    _ = try await store.insertFrame(NewFrame(time: noon, segmentID: segment, trigger: "t", text: "old", textSource: .ax, width: 1, height: 1, still: "\(day)/old.heic"))

    var settings = RickSettings()
    settings.timelineEnabled = false
    settings.timelineRetentionDays = 1
    let off = settings
    let service = TimelineService(store: store, sources: idleSources(now: noon + 3 * 86_400), settings: { off }, away: { nil })
    service.start()
    let gone = try await poll { try await store.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM frames") } == 0 && !FileManager.default.fileExists(atPath: still.path) }
    #expect(gone)

    await service.shutdown()
    await service.shutdown()
    service.apply()
    service.start()
    await #expect(throws: (any Error).self) { _ = try await store.openSegment(NewSegment(bundleID: "x", appName: "x", displayID: 1, start: noon)) }
}

@Test func backfillEmbedsClosedSegmentsThatLackAVectorAndSkipsOnesTheModelCannotEmbed() async throws {
    let embedder = MemoryEmbedder(revision: "r1") { $0.contains("bad") ? nil : [1, 0, 0] }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)", isDirectory: true)
    let store = TimelineStore(database: try .inMemory(), directory: directory, embedder: embedder)
    var ids: [Int64] = []
    for (offset, digest) in ["good one", "bad one", "good two"].enumerated() {
        let id = try await store.openSegment(NewSegment(bundleID: "com.test.app", appName: "App", displayID: 1, start: noon + Double(offset)))
        try await store.closeSegment(id, end: noon + 60, digest: digest)
        ids.append(id)
    }
    let service = TimelineService(store: store, sources: idleSources(now: noon), cadence: CaptureCadence(backfillBatch: 1), settings: { RickSettings() }, away: { nil })
    await service.backfill()
    #expect(try await store.segmentsMissingVector(revision: "r1", limit: 10).map(\.id) == [ids[1]])
}

@Test func stopReturnsWithinItsLimitWhenACaptureNeverFinishes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)", isDirectory: true)
    let store = TimelineStore(database: try .inMemory(), directory: directory, embedder: nil)
    var stuck = idleSources(now: noon)
    stuck.now = { Date() }
    stuck.hasPermissions = { true }
    stuck.frontApp = { AppRef(pid: 1, name: "App", bundleID: "com.test.app") }
    stuck.displays = { [1] }
    stuck.display = { _ in 1 }
    let entered = Mutex(false)
    stuck.read = { _ in
        entered.withLock { $0 = true }
        return await withUnsafeContinuation { (_: UnsafeContinuation<ScreenText?, Never>) in }
    }
    var cadence = CaptureCadence()
    cadence.stopLimit = 0.2
    cadence.debounce = 0.01
    var enabled = RickSettings()
    enabled.timelineEnabled = true
    let on = enabled
    let service = TimelineService(store: store, sources: stuck, cadence: cadence, settings: { on }, away: { nil })
    service.start()
    #expect(try await poll { entered.withLock { $0 } })
    let started = ContinuousClock.now
    await service.stop()
    #expect(ContinuousClock.now - started < .seconds(2))
}
