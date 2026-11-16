@testable import Rick
import Foundation
import os
import RChat
import REngine
import RHome
import RStore
import XCTest

@MainActor
final class AppEngineStartTests: XCTestCase {
    /// A home short enough for a real socket path, so the test decides where the socket would go.
    private func makeEngine() throws -> (AppEngine, RickCore, RickHome) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("rka" + UUID().uuidString.prefix(6), isDirectory: true)
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        return (try AppEngine(core: core, policy: .denyAll), core, home)
    }

    func testRoutinesStillFireWhenTheSocketCannotStartAndTheErrorStaysVisible() async throws {
        let (app, core, home) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: home.root) }
        let socket = try SocketLocation.resolve(home: home).path
        try FileManager.default.createDirectory(atPath: (socket as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: socket, contents: Data("not a socket".utf8))
        let shown = OSAllocatedUnfairLock(initialState: [String]())
        core.fireReminders = { due, _ in shown.withLock { $0 += due.map(\.name) } }
        let past = Date.now.addingTimeInterval(-600)
        _ = try await core.routineStore.add(RoutineDraft(name: "Stretch", prompt: "", schedule: .once(past.addingTimeInterval(60)), action: .remind), now: past)
        do { try await app.start(); XCTFail("A socket that cannot start is an error") } catch {
            XCTAssertFalse(error is EngineError && (error as? EngineError)?.message == EngineServer.alreadyRunning, "not the other-Rick case, which ends the launch")
        }
        let deadline = Date.now.addingTimeInterval(20)
        while shown.withLock({ $0.isEmpty }), Date.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(shown.withLock { $0 }, ["Stretch"], "the scheduler runs whether or not clients can connect")
        await app.stop()
    }
}
