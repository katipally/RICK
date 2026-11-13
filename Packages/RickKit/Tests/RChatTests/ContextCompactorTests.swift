import Foundation
import FoundationModels
import Testing
@testable import RChat

private func prompt(_ text: String) -> Transcript.Entry { .prompt(.init(segments: [.text(.init(content: text))])) }
private func reply(_ text: String) -> Transcript.Entry { .response(.init(segments: [.text(.init(content: text))])) }
private func calls(_ id: String, _ tool: String = "files") -> Transcript.Entry {
    .toolCalls(.init([.init(id: id, toolName: tool, arguments: GeneratedContent(properties: ["summary": id]))]))
}
private func output(_ id: String, _ text: String, _ tool: String = "files") -> Transcript.Entry {
    .toolOutput(.init(id: id, toolName: tool, segments: [.text(.init(content: text))]))
}
private let instructions = Transcript.Entry.instructions(.init(segments: [.text(.init(content: "You are Rick."))], toolDefinitions: []))

/// About four characters a token plus a fixed cost per entry, like a real tokenizer's order of magnitude.
@Sendable private func tokens(_ entries: [Transcript.Entry]) -> Int { entries.reduce(0) { $0 + 8 + "\($1)".count / 4 } }

private func texts(_ entries: [Transcript.Entry]) -> [String] {
    entries.flatMap { entry -> [String] in
        switch entry {
        case .prompt(let value): value.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
        case .response(let value): value.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
        case .toolOutput(let value): value.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
        default: []
        }
    }
}

/// `turns` earlier turns that each ran a tool with a 2,000 character result, then this turn's request and one live round.
private func conversation(turns: Int, liveOutput: String = "LIVE RESULT") -> (entries: [Transcript.Entry], turnStart: Int) {
    var entries = [instructions]
    for turn in 0..<turns {
        entries += [prompt("Request \(turn): " + String(repeating: "word ", count: 60)), calls("c\(turn)"), output("c\(turn)", String(repeating: "r\(turn) ", count: 700)), reply("Answer \(turn).")]
    }
    let start = entries.count
    return (entries + [prompt("CURRENT REQUEST"), calls("live"), output("live", liveOutput)], start)
}

private func compactor(context: Int, summarize: (@Sendable (String) async throws -> String)? = nil) -> ContextCompactor {
    ContextCompactor(limit: context - FoundationChatModel.replyBudget(requested: 512, contextSize: context) - 64, count: tokens, summarize: summarize)
}

@Test(arguments: [4_096, 8_192, 16_384, 32_768])
func aLongConversationFitsEveryContextSizeAndKeepsTheRequestAndTheLiveRound(context: Int) async throws {
    let (entries, start) = conversation(turns: 80)
    let fit = compactor(context: context)
    let result = try await fit.fit(entries, turnStart: start)
    #expect(tokens(result.entries) <= fit.limit && result.changed)
    let kept = texts(result.entries)
    #expect(kept.contains("CURRENT REQUEST") && kept.contains("LIVE RESULT"))
    #expect(result.entries.first.map { if case .instructions = $0 { true } else { false } } == true)
    #expect(kept.contains { $0.contains("Request 0:") }, "The first request stays in the digest")
    guard case .prompt(let current) = result.entries[result.turnStart], case .text(let text)? = current.segments.first else { Issue.record("turnStart must point at the request"); return }
    #expect(text.content == "CURRENT REQUEST")
}

@Test func whatFitsIsReturnedUntouched() async throws {
    let (entries, start) = conversation(turns: 1)
    let result = try await compactor(context: 32_768).fit(entries, turnStart: start)
    #expect(!result.changed && result.entries.count == entries.count)
}

@Test func zeroHistoryWithOnlyTheRequestFits() async throws {
    let result = try await compactor(context: 4_096).fit([instructions, prompt("hi")], turnStart: 1)
    #expect(!result.changed && result.entries.count == 2)
}

@Test func olderToolOutputsShrinkBeforeAnythingIsFoldedAndTheLiveRoundIsNeverPruned() async throws {
    let (entries, start) = conversation(turns: 6, liveOutput: String(repeating: "L", count: 3_000))
    let fit = ContextCompactor(limit: tokens(entries) - 1_500, count: tokens)
    let result = try await fit.fit(entries, turnStart: start)
    #expect(result.entries.count == entries.count, "Pruning keeps every entry")
    #expect(tokens(result.entries) <= fit.limit)
    let kept = texts(result.entries)
    #expect(kept.contains { $0.contains("Older tool output shortened") })
    #expect(kept.contains(String(repeating: "L", count: 3_000)), "The live round's output is whole")
    #expect(kept.contains { $0.hasPrefix("Request 5:") })
}

@Test func theModelsSummaryReplacesTheDigestWhenItIsShorter() async throws {
    let (entries, start) = conversation(turns: 40)
    let result = try await compactor(context: 8_192) { _ in "SHORT SUMMARY" }.fit(entries, turnStart: start)
    #expect(texts(result.entries).contains { $0.contains("SHORT SUMMARY") })
}

@Test(arguments: [0, 1])
func aFailingOrEmptySummarizerLeavesTheDeterministicDigest(mode: Int) async throws {
    struct Down: Error {}
    let (entries, start) = conversation(turns: 40)
    let summarize: @Sendable (String) async throws -> String = { _ in if mode == 0 { throw Down() } else { "  \n" } }
    let fit = compactor(context: 4_096, summarize: summarize)
    let result = try await fit.fit(entries, turnStart: start)
    #expect(tokens(result.entries) <= fit.limit)
    #expect(texts(result.entries).contains { $0.contains("Request 0:") && $0.contains("User:") })
}

@Test func cancellingTheSummarizerCancelsTheFit() async {
    let (entries, start) = conversation(turns: 40)
    await #expect(throws: CancellationError.self) {
        _ = try await compactor(context: 4_096) { _ in throw CancellationError() }.fit(entries, turnStart: start)
    }
}

@Test func oneEnormousRequestIsCutInTheMiddleToFit() async throws {
    let huge = String(repeating: "x", count: 2_000_000)
    let fit = compactor(context: 4_096)
    let result = try await fit.fit([instructions, prompt("START" + huge + "END")], turnStart: 1)
    #expect(result.requestClipped && tokens(result.entries) <= fit.limit)
    let kept = texts(result.entries)[0]
    #expect(kept.hasPrefix("START") && kept.hasSuffix("END") && kept.contains("characters cut here"))
}

@Test func aToolOutputBiggerThanTheWholeContextIsCutAsALastResort() async throws {
    let (entries, start) = conversation(turns: 3, liveOutput: String(repeating: "z", count: 5_000_000))
    let fit = compactor(context: 4_096)
    let result = try await fit.fit(entries, turnStart: start)
    #expect(tokens(result.entries) <= fit.limit)
    #expect(texts(result.entries).contains("CURRENT REQUEST"))
    #expect(texts(result.entries).contains { $0.contains("characters cut here") && $0.hasPrefix("z") })
}

@Test func instructionsThatAloneFillTheWindowFailHonestly() async {
    let big = Transcript.Entry.instructions(.init(segments: [.text(.init(content: String(repeating: "i", count: 100_000)))], toolDefinitions: []))
    await #expect(throws: ChatError.contextTooLarge) {
        _ = try await compactor(context: 4_096).fit([big, prompt("hi")], turnStart: 1)
    }
}

@Test func theDigestKeepsTheFirstRequestAndTheNewestLinesWithinItsCap() {
    var region: [Transcript.Entry] = []
    for turn in 0..<50 { region += [prompt("Request \(turn)"), reply("Answer \(turn)")] }
    let digest = ContextCompactor.digest(region, cap: 400)
    #expect(digest.count <= 400)
    #expect(digest.hasPrefix("User: Request 0") && digest.contains("Answer 49") && digest.contains("earlier lines left out"))
    #expect(ContextCompactor.digest([], cap: 400).isEmpty)
}

@Test func theDigestLeavesOutResultsOfWithheldToolsAndKeepsTheRest() {
    let region = [prompt("What happened in my 3pm meeting?"), calls("m", "meeting_search"), output("m", "Transcript: salary talk", "meeting_search"), calls("f"), output("f", "notes.txt contents", "files"), reply("Done.")]
    let held = ContextCompactor.digest(region, cap: 2_000, withholding: ["chat_search", "meeting_search"])
    #expect(!held.contains("salary") && held.contains("User: What happened") && held.contains("notes.txt contents") && held.contains("Rick: Done."))
    #expect(ContextCompactor.digest(region, cap: 2_000).contains("salary talk"))
}

@Test func aFoldHandsTheSummarizerNoWithheldResultsAndNoneWhenNothingIsWithheld() async throws {
    var entries = [instructions]
    for turn in 0..<40 { entries += [prompt("Request \(turn)"), calls("t\(turn)", "chat_search"), output("t\(turn)", "RESULT TEXT \(turn)", "chat_search"), reply("Answer \(turn).")] }
    let start = entries.count
    entries += [prompt("CURRENT REQUEST"), calls("live"), output("live", "LIVE")]
    let held = Box(), open = Box()
    func digests(withholding: Set<String>, into seen: Box) async throws {
        let fit = ContextCompactor(limit: 1_500, count: tokens, summarize: { seen.add($0); return "short" }, withholding: withholding)
        _ = try await fit.fit(entries, turnStart: start)
    }
    try await digests(withholding: ["chat_search"], into: held)
    try await digests(withholding: [], into: open)
    #expect(!held.digests.isEmpty && held.digests.allSatisfy { !$0.contains("RESULT TEXT") })
    #expect(open.digests.contains { $0.contains("RESULT TEXT") })
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ digest: String) { lock.withLock { all.append(digest) } }
    var digests: [String] { lock.withLock { all } }
}

@Test func aSqueezeAimsBelowWhatTheCountSaidFit() async throws {
    let (entries, start) = conversation(turns: 20)
    let fit = ContextCompactor(limit: .max, count: tokens)
    let before = tokens(entries)
    let result = try await fit.fit(entries, turnStart: start, squeeze: 0.75)
    #expect(result.changed && tokens(result.entries) <= before * 3 / 4)
}

private final class SummaryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var all = 0
    func hit() { lock.withLock { all += 1 } }
    var count: Int { lock.withLock { all } }
}

private func chat(turns: Int, reply: String? = nil, next: String) -> [NeutralMessage] {
    var messages: [NeutralMessage] = []
    for turn in 0..<turns { messages += [.user("question \(turn) " + String(repeating: "q", count: 200)), .assistant("answer \(turn) " + String(repeating: "a", count: 200))] }
    return messages + (reply.map { [.user("now"), .assistant($0)] } ?? []) + [.user(next)]
}

/// One local turn as `FoundationChatModel` runs it: prepare the history, then fit it.
private func fitTurn(_ request: ModelRequest, limit: Int, calls: SummaryCalls) async throws -> [Transcript.Entry] {
    let prepared = try LocalTranscript.prepare(request, limit: limit)
    let fit = ContextCompactor(limit: limit, count: tokens, summarize: { _ in calls.hit(); return "SUMMARY OF THE START" }, memory: request.folds, summarizedTurns: prepared.foldedTurns)
    let entries = prepared.instructions + prepared.history + [prepared.promptEntry]
    return try await fit.fit(entries, turnStart: entries.count - 1).entries
}

@Test func aFoldIsKeptSoTheNextOverLimitTurnReusesItInsteadOfSummarizingAgain() async throws {
    let first = ModelRequest(messages: chat(turns: 30, next: "now"), folds: FoldMemory())
    let limit = tokens(try LocalTranscript.prepare(first).history) / 2
    let calls = SummaryCalls()
    let one = try await fitTurn(first, limit: limit, calls: calls)
    #expect(calls.count == 1 && tokens(one) <= Int(Double(limit) * 0.6), "A fold leaves room for the turns after it")

    var next = ModelRequest(messages: chat(turns: 30, reply: "fine", next: "and then?"), folds: first.folds)
    let two = try await fitTurn(next, limit: limit, calls: calls)
    #expect(calls.count == 1, "The history is still over the limit unfolded, and the kept fold means no second summary")
    #expect(texts(two).starts(with: texts(one)), "The second prompt starts with the first, byte for byte, through the summary and the turns after it")
    #expect(texts(two).contains { $0.contains("SUMMARY OF THE START") } && tokens(two) <= limit)

    next.messages = chat(turns: 30, next: "now")
    let retry = try await fitTurn(next, limit: limit, calls: calls)
    #expect(calls.count == 1 && texts(retry) == texts(one), "A retry reads the same prompt")
}

@Test func aFoldFollowedByAnotherFoldKeepsCountingTheTurnsItCovers() async throws {
    let memory = FoldMemory()
    let calls = SummaryCalls()
    var messages = chat(turns: 30, next: "now")
    let limit = tokens(try LocalTranscript.prepare(ModelRequest(messages: messages)).history) / 2
    _ = try await fitTurn(ModelRequest(messages: messages, folds: memory), limit: limit, calls: calls)
    let before = try #require(memory.current).turns
    // Enough new turns to overflow again: the second fold covers the first one's turns plus more.
    for turn in 0..<40 { messages += [.assistant("reply \(turn) " + String(repeating: "r", count: 200)), .user("more \(turn) " + String(repeating: "m", count: 200))] }
    let entries = try await fitTurn(ModelRequest(messages: messages, folds: memory), limit: limit, calls: calls)
    let after = try #require(memory.current).turns
    #expect(calls.count == 2 && after > before && tokens(entries) <= limit)
    #expect(after <= messages.filter { $0.role == .user }.count - 1, "Never more turns than the history has")
}

@Test func aFoldWrittenForASmallerWindowIsNotUsedByALargerOne() throws {
    let memory = FoldMemory()
    memory.remember(ContextFold(turns: 5, summary: "S", limit: 1_000))
    let request = ModelRequest(messages: chat(turns: 8, next: "now"), folds: memory)
    #expect(try LocalTranscript.prepare(request, limit: 1_000).foldedTurns == 5)
    #expect(try LocalTranscript.prepare(request, limit: 1_001).foldedTurns == 0)
    memory.reset()
    #expect(try LocalTranscript.prepare(request, limit: 1_000).foldedTurns == 0)
}

@Test func aSummaryInTheHistoryIsDigestedWhole() {
    let region = ContextCompactor.summary("Earlier the user asked about taxes and about a trip to Lisbon in May.") + [prompt("next"), reply("ok")]
    #expect(ContextCompactor.digest(region, cap: 600).contains("Earlier summary: Earlier the user asked about taxes and about a trip to Lisbon in May."))
}

@Test func aMessagesContextLineIsReplayedWithItInTheHistoryButNotOnTheLatest() throws {
    var old = NeutralMessage.user("what time is it")
    old.context = "Now: 10:01."
    let request = ModelRequest(messages: [old, .assistant("ten"), .user("and now")], turnContext: "Now: 10:05.")
    let prepared = try LocalTranscript.prepare(request)
    #expect(texts(prepared.history).prefix(2).last == "<rick_context>\nNow: 10:01.\n</rick_context>")
    #expect(texts([prepared.promptEntry]).last == "<rick_context>\nNow: 10:05.\n</rick_context>")
    #expect(!texts(prepared.history).contains { $0.contains("Now: 10:05.") })
}
