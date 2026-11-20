import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

@Test func aUserMessageKeepsTheContextItWasSentWithAndAReplyKeepsItsReplay() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let segment = try await sessions.beginUserTurn().segmentID
    _ = try await sessions.append(role: .user, content: [.text("first")], status: .complete, to: segment)
    let kept = try #require(Replay(entries: [.reasoning("hm", signature: "SIG", producer: "Anthropic"), .response("Done.")]))
    var reply = Reply(text: "Done.")
    reply.attach(kept)
    let id = try await sessions.append(role: .assistant, content: [], status: .streaming, to: segment)
    try await sessions.updateStatus(messageID: id, status: .complete, content: reply.blocks)
    _ = try await sessions.append(role: .user, content: [.text("second")], status: .complete, to: segment)
    try await sessions.setTurnContext("It is 10:05.\nRecalled: tea", inSegment: segment)

    let transcript = await sessions.modelTranscript(from: await sessions.messages(inSegment: segment))
    #expect(transcript.map(\.role) == [.user, .assistant, .user])
    #expect(transcript[0].context == nil, "Only the newest user message takes the context")
    #expect(transcript[2].context == "It is 10:05.\nRecalled: tea")
    #expect(transcript[1].content.contains(.replay(kept)))
    #expect(transcript[1].plainText == "Done.")

    try await sessions.setTurnContext("", inSegment: segment)
    let cleared = await sessions.modelTranscript(from: await sessions.messages(inSegment: segment))
    #expect(cleared[2].context == nil, "An empty context clears it")
}

@Test func anUndoneCardMakesTheReplyReplayFromItsTextAndNotesTheUndo() throws {
    let kept = Replay(entries: [.response("Added the event.")])!
    var card = WidgetCard(id: "c", tree: try WidgetTree(json: #"{"type":"col","children":[{"type":"text","text":"Event added"}]}"#), fallback: "Event added")
    card.reverted = "Removed the event"
    let content: [ContentBlock] = [.text("Added the event."), .widget(card), .replay(kept)]
    let message = transcriptMessage(role: .assistant, content: content, status: .complete)
    #expect(message?.content.contains(.replay(kept)) == false)
    #expect(message?.content.contains(.text("Added the event.")) == true)
    #expect(transcriptMessage(role: .assistant, content: [.text("Plain."), .replay(kept)], status: .complete)?.content.contains(.replay(kept)) == true)
}

@Test func aStoppedReplyThatOnlyRanToolStepsStillReachesTheModel() {
    let step = ContentBlock.tool(ToolStep(id: "s1", name: "files", argument: "read a", status: .failed, result: "Stopped"))
    for status in [MessageRecord.Status.aborted, .interrupted] {
        #expect(transcriptMessage(role: .assistant, content: [step], status: status)?.content == [step, .text(cutOffMark)])
    }
    #expect(transcriptMessage(role: .assistant, content: [step], status: .error) == nil)
    #expect(transcriptMessage(role: .assistant, content: [], status: .aborted) == nil, "A stop that did nothing leaves nothing to send")
    #expect(transcriptMessage(role: .assistant, content: [.thinking("hm", signature: nil)], status: .aborted) == nil)
    let report = ContentBlock.tool(ToolStep(id: ToolStep.reportPrefix + "t", name: "Task finished", status: .done, result: "ok"))
    #expect(transcriptMessage(role: .assistant, content: [report], status: .complete) == nil, "A background note is for the person, never the model")
}

@Test func aConversationKeepsTheMemoryBlockItsFirstTurnReadUntilAFactIsForgotten() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let segment = try await sessions.beginUserTurn().segmentID
    #expect(await sessions.memoryBlock(for: segment) == nil)
    try await sessions.setMemoryBlock("- tea", for: segment)
    #expect(await sessions.memoryBlock(for: segment) == "- tea")
    try await sessions.scrubMemory(factID: "any")
    #expect(await sessions.memoryBlock(for: segment) == nil, "a forgotten fact must not come back from a stored block")
}

@Test func aReplysScreenshotsAreStoredAsFilesAndLoadBackAsTheSameBytesOrTheReplayIsDropped() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("replay-pictures-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let sessions = SessionManager(database: try RickDatabase.inMemory(), attachments: AttachmentStore(directory: directory))
    let segment = try await sessions.beginUserTurn().segmentID
    _ = try await sessions.append(role: .user, content: [.text("look")], status: .complete, to: segment)
    let picture = ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
    let kept = try #require(Replay(entries: [.calls([Replay.Call(id: "c", name: "computer", arguments: "{}")]), .output(id: "c", tool: "computer", text: "shot", failed: true, pictures: [picture]), .response("Done.")]))
    var reply = Reply(text: "Done.")
    reply.attach(kept)
    let id = try await sessions.append(role: .assistant, content: [], status: .streaming, to: segment)
    try await sessions.updateStatus(messageID: id, status: .complete, content: reply.blocks)

    let stored = await sessions.messages(inSegment: segment)
    let row = try #require(stored.last?.content.compactMap { if case .replay(let replay) = $0 { replay } else { nil } }.first)
    #expect(row.pictures.count == 1 && row.pictures[0].file != nil && row.pictures[0].base64Data.isEmpty, "The row names a file instead of holding the base64")

    let loaded = try #require(await sessions.modelTranscript(from: stored).last?.content.compactMap { if case .replay(let replay) = $0 { replay } else { nil } }.first)
    #expect(loaded.pictures.map(\.base64Data) == [picture.base64Data] && loaded.pictures.map(\.mediaType) == ["image/png"])
    guard case .output(_, _, _, let failed, _) = loaded.entries[1] else { Issue.record("Expected the result"); return }
    #expect(failed == true, "The failure flag is kept")

    try FileManager.default.removeItem(at: directory)
    let degraded = try #require(await sessions.modelTranscript(from: stored).last)
    #expect(!degraded.content.contains { if case .replay = $0 { true } else { false } } && degraded.plainText == "Done.", "A reply whose picture is gone replays from its text")
}
