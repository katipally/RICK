import Foundation
import GRDB
import RHome
import Testing
@testable import RStore

@Test func theTasksTableHasNoTargetColumnAndKeepsItsRows() throws {
    let queue = try DatabaseQueue()
    try RickDatabase.migrator().migrate(queue, upTo: "v20_task_target")
    try queue.write { try $0.execute(sql: "INSERT INTO tasks (id, origin, goal, status, progress, report, attempts, restarts, last_seq, created_at, updated_at, target) VALUES ('t1', 'chat', 'x', 'running', '', '', 0, 0, 0, 1, 1, 'old')") }
    try RickDatabase.migrator().migrate(queue)
    #expect(try queue.read { try $0.columns(in: "tasks").map(\.name) }.contains("target") == false)
    #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM tasks") } == 1)
}

@Test func anUnreadableDatabaseIsSetAsideAndAFreshOneOpens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(RickHome.databaseName)
    try Data(repeating: 0x41, count: 4096).write(to: file)
    let database = try await RickDatabase.open(directory: directory)
    try await database.close()
    let kept = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".corrupt-") }
    #expect(kept.count == 1)
}
