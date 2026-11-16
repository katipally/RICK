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
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        return (try AppEngine(core: core, policy: .denyAll), core, root)
    }

    func testTheStopAllOperationRunsTheAppsStopEverything() async throws {
        let (app, core, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        var stopped = 0
        core.stopEverything = { stopped += 1 }
        _ = try await app.engine.perform(.stopAll)
        XCTAssertEqual(stopped, 1)
    }

    func testStopAllEndsQueuedTasksForGood() async throws {
        let (app, core, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        var record = TaskRecord(id: "queued1", origin: TaskRecord.backgroundOrigin, goal: "wait")
        record.status = .queued
        _ = try await core.taskStore.create(record, events: [])
        await app.stopAll()
        let ended = try await core.taskStore.task("queued1")
        XCTAssertEqual(ended?.status, .cancelled)
    }
}
