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
    #expect(steered.map { text($0.content) } == "One two " + cutOffMark)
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
    #expect(amended.map { text($0.content) } == "One " + cutOffMark)
}

@Test func aStoppedReplyWithNothingInItKeepsItsMarkerButIsNeverSentAsAnEmptyMessage() async throws {
    let started = OSAllocatedUnfairLock(initialState: false)
    let (runner, sessions, histories) = try runner { c in
        if started.withLock({ defer { $0 = true }; return $0 }) { c.yield(.textSnapshot("Fine.")); c.yield(.stop(.endTurn)) } else { try await Task.sleep(for: .seconds(60)) }
    }
    let opened = try await runner.open(.new, content: [.text("go")], source: .cli)
    let turn = Task { await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "go", userWords: "go"), in: opened.segmentID, recorder: nil) { _ in } }
    while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
    turn.cancel()
    let result = await turn.value
    #expect(result.end == .stopped && result.replyStored)

    let stored = await sessions.messages(inSegment: opened.segmentID).filter { $0.role == .assistant }
    #expect(stored.map(\.status) == [.aborted] && stored.first?.content.isEmpty == true)
    #expect(stored.first?.reply.end == .stopped)

    for reload in [false, true] {
        if reload { runner.forget(opened.segmentID) }
        let next = try await runner.open(.existing(opened.segmentID), content: [.text("again")], source: .cli)
        _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "again", userWords: "again"), in: next.segmentID, recorder: nil) { _ in }
        #expect(histories.withLock { $0.last }?.contains { $0.role == .assistant && text($0.content).isEmpty } == false)
    }
}

@Test func aReplyStoppedAfterToolStepsButBeforeAnyTextIsSavedAndReadByTheNextTurn() async throws {
    let ready = OSAllocatedUnfairLock(initialState: false)
    let (runner, sessions, histories) = try runner { c in
        if ready.withLock({ $0 }) { c.yield(.stop(.endTurn)); return }
        c.yield(.toolStep(.started(id: "s1", name: "files", argument: "read a")))
        c.yield(.toolStep(.finished(id: "s1", status: .done, result: "1 line", duration: 0.1)))
        c.yield(.toolDetail(id: "s1", name: "files", arguments: #"{"path":"a"}"#, result: "RESULT"))
        c.yield(.toolStep(.started(id: "s2", name: "shell", argument: "sleep")))
        ready.withLock { $0 = true }
        try await Task.sleep(for: .seconds(60))
    }
    let opened = try await runner.open(.new, content: [.text("go")], source: .cli)
    let turn = Task { await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "go", userWords: "go"), in: opened.segmentID, recorder: nil) { _ in } }
    while !ready.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(200))
    turn.cancel()
    #expect(await turn.value.end == .stopped)

    let stored = try #require(await sessions.messages(inSegment: opened.segmentID).last { $0.role == .assistant })
    #expect(stored.status == .aborted && stored.reply.text.isEmpty)
    let steps = stored.reply.parts.compactMap { if case .tool(let step) = $0 { step } else { nil } }
    #expect(steps.map(\.status) == [.done, .cancelled] && steps.last?.result == "Stopped" && steps.first?.call?.result == "RESULT")

    for reload in [false, true] {
        if reload { runner.forget(opened.segmentID) }
        let next = try await runner.open(.existing(opened.segmentID), content: [.text("again")], source: .cli)
        _ = await runner.run(TurnJob(taskID: nil, source: .cli, prompt: "again", userWords: "again"), in: next.segmentID, recorder: nil) { _ in }
        let kept = try #require(histories.withLock { $0.last }?.first { $0.role == .assistant })
        #expect(kept.content.filter { if case .tool = $0 { true } else { false } }.count == 2, "reload: \(reload)")
    }
}
