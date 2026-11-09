@testable import Rick
import Foundation
import RChat
import REngine
import RHome
import RStore
import XCTest

@MainActor
final class StopEverythingTests: XCTestCase {
    private func makeEngine() throws -> (AppEngine, RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-stop-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home, timeline: nil)
        return (try AppEngine(core: core), core, root)
    }

    func testTheStopAllOperationRunsTheAppsStopEverything() async throws {
        let (app, core, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        var stopped = 0
        core.stopEverything = { stopped += 1 }
        _ = try await app.engine.perform(.stopAll)
        XCTAssertEqual(stopped, 1)
    }

    func testStopAllEndsQueuedTasksForGoodAndLeavesTimeTravelAsSet() async throws {
        let (app, core, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        try core.setTimelineEnabled(true)
        var changes = 0
        core.onTimelineChange = { changes += 1 }
        var record = TaskRecord(id: "queued1", origin: TaskRecord.backgroundOrigin, goal: "wait")
        record.status = .queued
        _ = try await core.taskStore.create(record, events: [])
        await app.stopAll()
        let ended = try await core.taskStore.task("queued1")
        XCTAssertEqual(ended?.status, .cancelled)
        XCTAssertTrue(core.settingsFile.value.timelineEnabled && !core.settingsFile.value.timelinePaused)
        XCTAssertEqual(changes, 0, "Time Travel was not told to change")
    }
}
