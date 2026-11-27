import Foundation
import os
import RHome
import RMCP
import RStore
import Testing
@testable import RChat
@testable import REngine

/// A model that folds the conversation it is given before it answers, so the runner's fold save runs.
private struct FoldingModel: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        request.folds?.remember(ContextFold(turns: 1, summary: "Earlier turns.", limit: 1_000))
        return AsyncThrowingStream { c in c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)); c.finish() }
    }
}

@Test func aTurnRunsUnderItsMessageAndSurfaceAndTellsHowItEnded() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let seen = OSAllocatedUnfairLock(initialState: [MemoryWriter?]())
    let endings = OSAllocatedUnfairLock(initialState: [TurnEnding]())
    let runner = TurnRunner(store: TaskStore(database: database), waits: nil, sessions: sessions) { job in
        seen.withLock { $0.append(MemoryWriter.current) }
        return PreparedTurn(model: FakeModel { c in c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }, request: ModelRequest(messages: [.user(job.prompt)]),
                            learned: { ending in endings.withLock { $0.append(ending) } })
    }
    let opened = try await runner.open(.new, content: [.text("remember my cat")], source: .notch)
    var job = TurnJob(taskID: nil, source: .notch, prompt: "remember my cat", userWords: "remember my cat")
    (job.channel, job.messageID) = (.telegram, opened.userMessageID)
    _ = await runner.run(job, in: opened.segmentID, recorder: nil) { _ in }
    #expect(seen.withLock { $0 } == [MemoryWriter(path: .tool, messageID: opened.userMessageID, surface: "telegram")])
    let chat = try #require(endings.withLock { $0.first })
    #expect(chat.goal == "remember my cat" && chat.request == "remember my cat" && chat.end == .complete && chat.reply == "Done." && chat.conversation == opened.segmentID)

    _ = await runner.run(TurnJob(taskID: nil, source: .task, prompt: "A brief the chat model wrote", userWords: ""), in: nil, recorder: nil) { _ in }
    _ = await runner.run(TurnJob(taskID: nil, source: .routine, prompt: "Summarise my inbox", userWords: "", storedPrompt: true), in: nil, recorder: nil) { _ in }
    let later = endings.withLock { Array($0.dropFirst()) }
    #expect(later.map(\.request) == [nil, "Summarise my inbox"] && later.allSatisfy { $0.goal == nil })
    #expect(seen.withLock { $0.last } == MemoryWriter(path: .tool, surface: "routine"))
}

@Test func theAppIsToldOnceAConversationsFoldIsSaved() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let runner = TurnRunner(store: TaskStore(database: database), waits: nil, sessions: sessions) { job in
        PreparedTurn(model: FoldingModel(), request: ModelRequest(messages: [.user(job.prompt)]))
    }
    let folded = OSAllocatedUnfairLock(initialState: [String]())
    runner.whenFolded { id in folded.withLock { $0.append(id) } }
    let opened = try await runner.open(.new, content: [.text("go on")], source: .notch)
    _ = await runner.run(TurnJob(taskID: nil, source: .notch, prompt: "go on", userWords: "go on"), in: opened.segmentID, recorder: nil) { _ in }
    for _ in 0..<200 where folded.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(folded.withLock { $0 } == [opened.segmentID])
}
