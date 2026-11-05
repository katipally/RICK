import Foundation
import RStore
import Testing
@testable import RChat

@Test func aPrunedTaskIsNotImportedAgainFromItsLegacyFileAndTheFileStays() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let tasks = directory.appendingPathComponent("tasks")
    var policy = TaskRetention()
    policy.keepFinished = 0
    let store = TaskStore(database: try await RickDatabase.open(directory: directory), retention: policy)
    let journal = AgentTaskJournal(store: store)
    let id = UUID().uuidString
    try writeLegacyTask(id: id, status: "failed", in: tasks)
    #expect(try await journal.importLegacy(from: tasks) == 1)
    #expect(try await store.enforceRetention() == 1)
    #expect(try await store.task(id) == nil)
    #expect(try await journal.importLegacy(from: tasks) == 0)
    #expect(try await store.task(id) == nil)
    #expect(FileManager.default.fileExists(atPath: tasks.appendingPathComponent(id + ".json").path))

    let reopened = AgentTaskJournal(store: TaskStore(database: try await RickDatabase.open(directory: directory)))
    #expect(try await reopened.importLegacy(from: tasks) == 0)
}
