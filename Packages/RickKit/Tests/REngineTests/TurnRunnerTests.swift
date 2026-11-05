import Foundation
import os
import RChat
import RStore
import Testing
@testable import REngine

/// A runner over an in-memory store whose model says `script` and which keeps the history each turn was given.
private func runner(_ script: @escaping @Sendable (AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) async throws -> Void) throws -> (TurnRunner, SessionManager, OSAllocatedUnfairLock<[[NeutralMessage]]>) {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let histories = OSAllocatedUnfairLock(initialState: [[NeutralMessage]]())
    let runner = TurnRunner(store: TaskStore(database: database), waits: nil, sessions: sessions) { job in
        histories.withLock { $0.append(job.history) }
        return PreparedTurn(model: FakeModel(script: script), request: ModelRequest(messages: job.history + [.user(job.prompt)]))
    }
    return (runner, sessions, histories)
}

private func text(_ content: [ContentBlock]) -> String { content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined() }

@Test func aSteeredReplyCutToWhatWasShownIsSavedAndRememberedAsStopped() async throws {
    let (runner, sessions, histories) = try runner { c in
        c.yield(.textSnapshot("One two three four"))
        c.yield(.steered("Also this"))
        c.yield(.textSnapshot("One two three four Done."))
        c.yield(.stop(.endTurn))
    }
    let opened = try await runner.open(.new, content: [.text("go")], source: .cli)
    _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "go", userWords: "go", revealed: { [0: "One two "] }), in: opened.segmentID, recorder: nil) { _ in }

    let replies = await sessions.messages(inSegment: opened.segmentID).filter { $0.role == .assistant }
    #expect(replies.map(\.status) == [.aborted, .complete])
    #expect(text(replies[0].content) == "One two ")

    let next = try await runner.open(.existing(opened.segmentID), content: [.text("again")], source: .cli)
    _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "again", userWords: "again"), in: next.segmentID, recorder: nil) { _ in }
    let steered = histories.withLock { $0.last }?.first { $0.role == .assistant }
    #expect(steered.map { text($0.content) } == "One two ")
}

@Test func aSteeredReplyShownInFullStaysComplete() async throws {
    let (runner, sessions, _) = try runner { c in
        c.yield(.textSnapshot("All of it."))
        c.yield(.steered("Also this"))
        c.yield(.textSnapshot("All of it. Done."))
        c.yield(.stop(.endTurn))
    }
    let opened = try await runner.open(.new, content: [.text("go")], source: .cli)
    _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "go", userWords: "go", revealed: { [0: "All of it."] }), in: opened.segmentID, recorder: nil) { _ in }
    let replies = await sessions.messages(inSegment: opened.segmentID).filter { $0.role == .assistant }
    #expect(replies.map(\.status) == [.complete, .complete])
}

@Test func anAmendedReplyIsWhatTheNextTurnReads() async throws {
    let (runner, _, histories) = try runner { c in c.yield(.textSnapshot("One two three.")); c.yield(.stop(.endTurn)) }
    let opened = try await runner.open(.new, content: [.text("go")], source: .cli)
    _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "go", userWords: "go"), in: opened.segmentID, recorder: nil) { _ in }
    runner.amendLastReply(in: opened.segmentID, content: [.text("One ")], status: .aborted)

    let next = try await runner.open(.existing(opened.segmentID), content: [.text("again")], source: .cli)
    _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "again", userWords: "again"), in: next.segmentID, recorder: nil) { _ in }
    let amended = histories.withLock { $0.last }?.first { $0.role == .assistant }
    #expect(amended.map { text($0.content) } == "One ")
}
