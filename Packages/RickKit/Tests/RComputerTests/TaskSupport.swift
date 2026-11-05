import Foundation
import RStore
@testable import RChat

func openJournal(in directory: URL) async throws -> AgentTaskJournal {
    AgentTaskJournal(store: TaskStore(database: try await RickDatabase.open(directory: directory)))
}

/// A task file in the layout the JSON journal wrote.
func writeLegacyTask(id: String, status: String, verified: Bool = false, in directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let verification = verified ? #","verification":{"satisfied":true,"evidence":"checked","checkedAt":0}"# : ""
    let json = #"{"id":"\#(id)","goal":"Old goal","status":"\#(status)","progress":"old progress","report":"old report","attempts":3,"createdAt":1000,"updatedAt":2000\#(verification)}"#
    try json.write(to: directory.appendingPathComponent(id + ".json"), atomically: true, encoding: .utf8)
}
