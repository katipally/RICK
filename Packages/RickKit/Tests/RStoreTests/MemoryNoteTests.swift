import Foundation
import RChat
@testable import RHome
import Testing
@testable import RStore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private func fact(_ id: String, _ text: String) -> MemoryFact { MemoryFact(id: id, text: text, source: "q", created: start, origin: "chat") }

@Test func aConversationKeepsItsMemoryNoteUntilItGoesStaleAndTheFoldKeepsIt() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let chat = try await sessions.startConversation(source: "notch", now: start)
    let tea = fact("a", "The user drinks tea.")
    let first = await sessions.memoryNote(for: chat, core: MemoryCore(aboutYou: "Name: Sam", facts: [tea], limit: 4_000), now: start)
    #expect(first.delta == nil && first.snapshot.text.contains("drinks tea"))

    let second = await sessions.memoryNote(for: chat, core: MemoryCore(aboutYou: "Name: Sam", facts: [tea, fact("b", "The user likes jazz.")], limit: 4_000), now: start.addingTimeInterval(60))
    #expect(second.snapshot == first.snapshot, "the same bytes while it is not stale")
    #expect(second.delta?.contains("+ The user likes jazz.") == true)

    try await sessions.setFold(FoldSnapshot(summary: "Earlier.", turns: 0, limit: 1_000, pruned: []), for: chat)
    #expect(await sessions.memoryNote(for: chat, core: MemoryCore(aboutYou: "Name: Sam", facts: [tea], limit: 4_000), now: start).snapshot == first.snapshot, "saving a fold keeps the note")

    let renamed = await sessions.memoryNote(for: chat, core: MemoryCore(aboutYou: "Name: Ada", facts: [tea], limit: 4_000), now: start.addingTimeInterval(120))
    #expect(renamed.delta == nil && renamed.snapshot.text.contains("Name: Ada"))
    #expect(await sessions.fold(for: chat)?.fold.summary == "Earlier.", "taking a note keeps the fold")
}
