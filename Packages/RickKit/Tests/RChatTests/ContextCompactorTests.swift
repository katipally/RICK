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

@Test func aSqueezeAimsBelowWhatTheCountSaidFit() async throws {
    let (entries, start) = conversation(turns: 20)
    let fit = ContextCompactor(limit: .max, count: tokens)
    let before = tokens(entries)
    let result = try await fit.fit(entries, turnStart: start, squeeze: 0.75)
    #expect(result.changed && tokens(result.entries) <= before * 3 / 4)
}
