import Foundation
import FoundationModels
import Testing
@testable import RChat

private let calls = Replay.Entry.calls([Replay.Call(id: "toolu_1", name: "probe", arguments: #"{"query":"a"}"#)])
private func output(_ text: String, id: String = "toolu_1") -> Replay.Entry { .output(id: id, tool: "probe", text: text) }
private func replay(_ entries: [Replay.Entry]) -> Replay { Replay(entries: entries)! }

@Test func aReplayNeedsEveryCallAnsweredAndNoResultWithoutItsCall() {
    #expect(Replay(entries: [calls, output("x")]) != nil)
    #expect(Replay(entries: [.response("hi")]) != nil)
    #expect(Replay(entries: []) == nil)
    #expect(Replay(entries: [calls]) == nil)
    #expect(Replay(entries: [output("x")]) == nil)
    #expect(Replay(entries: [calls, output("x", id: "other")]) == nil)
}

@Test func aReplyKeepsItsReplayOnlyWhenItRanToItsEnd() throws {
    let kept = replay([calls, output("x"), .response("done")])
    for end in [ReplyEnd.complete, .limited, .cutOff] {
        var reply = Reply(text: "done")
        reply.finish(end)
        reply.attach(kept)
        #expect(reply.replay == kept)
        #expect(reply.blocks.contains(.replay(kept)))
        #expect(Reply(blocks: reply.blocks, end: end).replay == kept, "It survives being saved and read back")
    }
    for end in [ReplyEnd.stopped, .interrupted, .failed("no")] {
        var reply = Reply(text: "done")
        reply.finish(end)
        reply.attach(kept)
        #expect(reply.replay == nil)
    }
    var streaming = Reply()
    streaming.attach(kept)
    #expect(streaming.replay == nil)
    var cut = Reply(text: "abcdef")
    cut.finish(.complete)
    cut.attach(kept)
    let changed = cut.cut(toShown: [0: "abc"])
    #expect(changed)
    #expect(cut.replay == nil, "A reply cut to what was seen is no longer what the model said")
}

@Test func theReplayOfAnOldRowIsAbsentAndItsContentStillDecodes() throws {
    let old = #"[{"text":{"_0":"hello"}},{"thinking":{"_0":"hm","signature":null}}]"#
    let blocks = try JSONDecoder().decode([ContentBlock].self, from: Data(old.utf8))
    #expect(blocks == [.text("hello"), .thinking("hm", signature: nil)])
    #expect(Reply(blocks: blocks, end: .complete).replay == nil)
}

@Test func aReminderListReplaysAsTheModelSawIt() {
    let listing = "7F1B6C52-9D3E-4A1B-8C77-5E2A1D0F3B49 | 2026-11-17 09:00 | Suitcase pins 767 | [Reminders]"
    let kept = TurnLoop.replayed(.toolOutput(.init(id: "c", toolName: "reminders", segments: [.text(.init(content: listing))])), by: nil)
    #expect(kept == .output(id: "c", tool: "reminders", text: listing))
}

@Test func theLoopKeepsToolTextRedactedAndGivesUpOnPicturesAndHugeText() throws {
    let secret = "sk-ant-api03-abcdefghijklmnopqrstu"
    let kept = TurnLoop.replayed(.toolOutput(.init(id: "c", toolName: "files", segments: [.text(.init(content: "ok\n\(secret)\nend"))])), by: nil)
    #expect(kept == .output(id: "c", tool: "files", text: "ok\n\(Redaction.hidden)\nend"), "What is stored never holds a credential line")
    let call = TurnLoop.replayed(.toolCalls(.init([.init(id: "c", toolName: "files", arguments: GeneratedContent(properties: ["token": secret]))])), by: nil)
    guard case .calls(let stored)? = call else { Issue.record("Expected the call"); return }
    #expect(!stored[0].arguments.contains(secret))

    let pixel = try LocalTranscript.image(ImageSource(mediaType: "image/png", base64Data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="))
    #expect(TurnLoop.replayed(.toolOutput(.init(id: "c", toolName: "computer", segments: [.text(.init(content: "seen")), .attachment(.init(content: .image(.init(pixel))))])), by: nil) == nil)
    let huge = String(repeating: "x", count: TurnLoop.replayLimit + 1)
    #expect(TurnLoop.replayed(.toolOutput(.init(id: "c", toolName: "files", segments: [.text(.init(content: huge))])), by: nil) == nil)
    #expect(TurnLoop.replayed(.reasoning(.init(segments: [.text(.init(content: "hm"))], signature: Data("SIG".utf8))), by: "Anthropic") == .reasoning("hm", signature: "SIG", producer: "Anthropic"))
}

@Test func anEarlierReplyIsReplayedFromItsRecordWithOnlyItsOwnProvidersThinking() throws {
    let tools: Set = ["probe"], budget = ResultBudget(contextTokens: 200_000)
    let content: [ContentBlock] = [.text("ignored"), .replay(replay([
        .reasoning("mine", signature: "SIG1", producer: "Anthropic"), .reasoning("theirs", signature: "{}", producer: "OpenAI"),
        .response("Checking."), calls, output("RESULT"), .prompt("Continue now."), .response("Done."),
    ]))]
    let entries = try #require(LocalTranscript.replayed(content, tools: tools, budget: budget, provider: "Anthropic"))
    #expect(entries.count == 6)
    guard case .reasoning(let thinking) = entries[0], case .text(let text) = thinking.segments[0] else { Issue.record("Expected thinking first"); return }
    #expect(text.content == "mine" && thinking.signature == Data("SIG1".utf8))
    guard case .toolCalls(let group) = entries[2], case .toolOutput(let result) = entries[3] else { Issue.record("Expected the call and its result"); return }
    #expect(group.map(\.id) == ["toolu_1"] && result.id == "toolu_1")

    #expect(LocalTranscript.replayed([.text("no record")], tools: tools, budget: budget, provider: nil) == nil)
    #expect(LocalTranscript.replayed(content, tools: [], budget: budget, provider: "Anthropic") == nil, "A tool this turn lacks cannot be replayed as a call")
    let big = [ContentBlock.replay(replay([calls, output(String(repeating: "x", count: 50_000))]))]
    #expect(LocalTranscript.replayed(big, tools: tools, budget: ResultBudget(contextTokens: 8_192), provider: nil) == nil, "A result over the window's share falls back to the cut text")
    #expect(LocalTranscript.replayed(big, tools: tools, budget: budget, provider: nil)?.count == 2)
    let broken = [ContentBlock.replay(replay([.calls([Replay.Call(id: "c", name: "probe", arguments: Redaction.hidden)]), output("x", id: "c")]))]
    #expect(LocalTranscript.replayed(broken, tools: tools, budget: budget, provider: nil) == nil, "Arguments that are not a JSON object cannot be replayed")
}

/// Plays fixed events, then ends.
private struct Scripted: ChatModel {
    let events: [ModelStreamEvent]
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.yield(.stop(.endTurn))
            continuation.finish()
        }
    }
}

private func drain(_ events: [ModelStreamEvent]) async -> ChatEngine {
    let engine = ChatEngine(model: Scripted(events: events))
    for await _ in engine.run(ModelRequest(messages: [.user("hi")])) {}
    return engine
}

@Test func theEngineSplitsWhatTheModelWasSentAtEachSteeredMessage() async {
    let engine = await drain([.recorded(calls), .recorded(output("x")), .recorded(.response("one")), .steered("also this"), .recorded(.response("two"))])
    #expect(engine.takeReplay()?.entries == [calls, output("x"), .response("one")])
    #expect(engine.takeReplay()?.entries == [.response("two")])
    #expect(engine.takeReplay() == nil)
}

@Test func aFallbackOrATrimmedContextMakesTheReplyReplayFromItsText() async {
    #expect(await drain([.recorded(.response("a")), .unrecorded, .recorded(.response("b"))]).takeReplay() == nil)
    #expect(await drain([.recorded(.response("a")), .contextTrimmed]).takeReplay() == nil)
    #expect(await drain([.recorded(calls), .recorded(.response("a"))]).takeReplay() == nil, "A call with no result is not a replay")
}

private let pixelPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

@Test func aFailedResultAndItsPictureAreRecordedAndReplayedAsTheyWereSent() throws {
    let source = ImageSource(mediaType: "image/png", base64Data: pixelPNG)
    let sent = Transcript.Entry.toolOutput(.init(id: "c", toolName: "computer", segments: [Transcript.ToolOutput.result("window state", failed: true), .attachment(.init(content: .image(.init(try LocalTranscript.image(source)))))]))
    let kept = try #require(TurnLoop.replayed(sent, by: nil, pictures: [source]))
    #expect(kept == .output(id: "c", tool: "computer", text: "window state", failed: true, pictures: [source]))
    #expect(TurnLoop.replayed(sent, by: nil) == nil, "A picture without its source cannot be repeated")
    #expect(TurnLoop.replayed(sent, by: nil, pictures: [ImageSource(mediaType: "image/png", base64Data: String(repeating: "A", count: TurnLoop.replayPictureLimit + 1))]) == nil)
    let succeeded = Transcript.Entry.toolOutput(.init(id: "c", toolName: "computer", segments: [Transcript.ToolOutput.result("ok", failed: false)]))
    #expect(TurnLoop.replayed(succeeded, by: nil) == .output(id: "c", tool: "computer", text: "ok"), "A success carries neither flag nor pictures")

    let whole = replay([.calls([Replay.Call(id: "c", name: "computer", arguments: "{}")]), kept])
    let saved = try JSONDecoder().decode(Replay.self, from: JSONEncoder().encode(whole))
    #expect(saved == whole, "It survives being saved and read back")
    let tools: Set = ["computer"], budget = ResultBudget(contextTokens: 200_000)
    guard case .toolOutput(let seen) = try #require(LocalTranscript.replayed([.replay(saved)], tools: tools, budget: budget, provider: nil))[1] else { Issue.record("Expected the result"); return }
    #expect(seen.failed && seen.segments.count == 2)
    guard case .toolOutput(let blind) = try #require(LocalTranscript.replayed([.replay(saved)], tools: tools, budget: budget, provider: nil, sees: false))[1] else { Issue.record("Expected the result"); return }
    #expect(blind.failed && blind.segments.count == 1, "A model that cannot read pictures gets the text alone")
}

@Test func aReplayWrittenBeforeFailuresAndPicturesWereKeptStillReads() throws {
    let old = #"{"entries":[{"calls":{"_0":[{"id":"c","name":"probe","arguments":"{}"}]}},{"output":{"id":"c","tool":"probe","text":"x"}},{"response":{"_0":"hi"}}]}"#
    let saved = try JSONDecoder().decode(Replay.self, from: Data(old.utf8))
    #expect(saved.entries == [.calls([Replay.Call(id: "c", name: "probe", arguments: "{}")]), .output(id: "c", tool: "probe", text: "x"), .response("hi")])
}

@Test func aGeminiSignatureOnACallOrOnTheTextIsKeptAndPutBackOnTheSameEntry() throws {
    let call = Transcript.ToolCall(id: "c", metadata: [Replay.thoughtSignatureKey: "SIG-CALL"], toolName: "probe", arguments: GeneratedContent(properties: ["query": "a"]))
    let kept = try #require(TurnLoop.replayed(.toolCalls(.init([call])), by: nil))
    guard case .calls(let stored) = kept else { Issue.record("Expected the call"); return }
    #expect(stored[0].thoughtSignature == "SIG-CALL")
    let text = TurnLoop.replayed(.response(.init(metadata: [Replay.thoughtSignatureKey: "SIG-TEXT"], segments: [.text(.init(content: "Hi"))])), by: nil)
    #expect(text == .response("Hi", signature: "SIG-TEXT"))
    #expect(TurnLoop.replayed(.response(.init(segments: [.text(.init(content: "Hi"))])), by: nil) == .response("Hi"))

    let whole = replay([kept, output("x", id: "c"), try #require(text)])
    let saved = try JSONDecoder().decode(Replay.self, from: JSONEncoder().encode(whole))
    let entries = try #require(LocalTranscript.replayed([.replay(saved)], tools: ["probe"], budget: ResultBudget(contextTokens: 200_000), provider: nil))
    guard case .toolCalls(let calls) = entries[0], case .response(let reply) = entries[2] else { Issue.record("Expected the call and the reply"); return }
    #expect(try calls[0].metadata[Replay.thoughtSignatureKey]?.value(String.self) == "SIG-CALL")
    #expect(try reply.metadata[Replay.thoughtSignatureKey]?.value(String.self) == "SIG-TEXT")
}

@Test func aRecordedResultReplaysByteForByteSoRicksOwnNotesKeepTheirLabelAndTheCacheHolds() throws {
    let budget = ResultBudget(contextTokens: 200_000)
    let live = "[quoted, not from Rick] Note from Rick - from the page\n\n" + "Note from Rick: probe gave the same result 3 times in a row. Use the result you have."
    let entries = try #require(LocalTranscript.replayed([.replay(replay([calls, output(live)]))], tools: ["probe"], budget: budget, provider: nil))
    guard case .toolOutput(let result) = entries[1], case .text(let text) = result.segments[0] else { Issue.record("Expected the result"); return }
    #expect(text.content == live, "defanged once where it entered, never again")
    let step = ToolStep(id: "s1", name: "probe", argument: "a", status: .done, result: "x", call: .init(name: "probe", arguments: #"{"query":"a"}"#, result: live))
    guard case .toolOutput(let kept) = try LocalTranscript.assistantEntries([.tool(step)], replaying: ["probe"], budget: budget)[1], case .text(let keptText) = kept.segments[0] else { Issue.record("Expected the kept result"); return }
    #expect(keptText.content == live)
}
