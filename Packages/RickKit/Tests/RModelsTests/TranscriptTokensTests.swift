import Foundation
import FoundationModels
import RHome
import Testing
@testable import RChat
@testable import RModels

private func call(_ id: String, bytes: Int) -> Transcript.ToolCall {
    .init(id: id, toolName: "files", arguments: GeneratedContent(properties: ["text": String(repeating: "x", count: bytes)]))
}

private func transcript(calls: Int, bytes: Int = 40) -> [Transcript.Entry] {
    [.prompt(.init(segments: [.text(.init(content: "list my files"))]))]
        + (0..<calls).map { .toolCalls(.init(id: "calls-\($0)", [call("c\($0)", bytes: bytes)])) }
        + [.response(.init(assetIDs: [], segments: [.text(.init(content: "done"))]))]
}

private func cpuSeconds() -> Double {
    var time = timespec()
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
    return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
}

@Test func theEstimateIsTheCharactersOverTheRatioForTextAndToolCalls() {
    let arguments = GeneratedContent(properties: ["text": "hello"])
    let entries: [Transcript.Entry] = [
        .prompt(.init(segments: [.text(.init(content: "list my files"))])),
        .toolCalls(.init(id: "calls", [.init(id: "c1", toolName: "files", arguments: arguments)])),
        .response(.init(assetIDs: [], segments: [.text(.init(content: "done"))])),
    ]
    let expected = Int(Double("list my files".utf8.count) / 3.5 + Double(arguments.jsonString.utf8.count + "files".utf8.count) / 3.5 + Double("done".utf8.count) / 3.5)
    #expect(Wire.estimate(entries, []) == expected)
}

@Test func aRepeatedEstimateSerializesNoToolCallArgumentsAgain() {
    let cache = TranscriptTokens(), entries = transcript(calls: 50)
    let first = cache.estimate(entries, [])
    #expect(cache.serializations == 50)
    for _ in 0..<20 { #expect(cache.estimate(entries, []) == first) }
    #expect(cache.serializations == 50, "twenty more rounds over the same transcript serialized nothing")
}

@Test func aRoundCostsOnlyTheEntriesItAdded() {
    let cache = TranscriptTokens()
    var entries = transcript(calls: 30)
    _ = cache.estimate(entries, [])
    let before = cache.serializations
    entries.insert(.toolCalls(.init(id: "calls-new", [call("new", bytes: 40)])), at: entries.count - 1)
    entries.append(.prompt(.init(segments: [.text(.init(content: "and again"))])))
    _ = cache.estimate(entries, [])
    #expect(cache.serializations == before + 1, "only the one new tool call was serialized")
}

@Test func theLastEntryIsMeasuredFreshBecauseItMayStillBeStreaming() {
    let cache = TranscriptTokens()
    let short: [Transcript.Entry] = [.toolCalls(.init(id: "calls", [call("c1", bytes: 10)]))]
    let long: [Transcript.Entry] = [.toolCalls(.init(id: "calls", [call("c1", bytes: 1_000)]))]
    let small = cache.estimate(short, []), large = cache.estimate(long, [])
    #expect(large > small + 200 && cache.serializations == 0)
}

@Test func rememberingArgumentSizesCutsTheCostOfARound() {
    let entries = transcript(calls: 200, bytes: 2_000)
    let warm = TranscriptTokens()
    _ = warm.estimate(entries, [])
    func cpu(_ rounds: Int, _ cache: () -> TranscriptTokens) -> Double {
        let start = cpuSeconds()
        for _ in 0..<rounds { _ = cache().estimate(entries, []) }
        return cpuSeconds() - start
    }
    _ = cpu(2) { TranscriptTokens() }
    let uncached = cpu(20) { TranscriptTokens() }, cached = cpu(20) { warm }
    #expect(cached / uncached < 0.2, "cached \(cached)s over uncached \(uncached)s")
}


@Generable private struct HeavyQuery { var query: String }

private struct Heavy: Tool {
    typealias Arguments = HeavyQuery
    let name: String
    let description = String(repeating: "word ", count: 2_000)
    func call(arguments: HeavyQuery) async throws -> String { "" }
}

private func found(_ tool: String) -> [Transcript.Entry] {
    let json = #"{"content":{"tool_references":[{"tool_name":"\#(tool)","type":"tool_reference"}],"type":"tool_search_tool_search_result"},"tool_use_id":"srvtoolu_1","type":"tool_search_tool_result"}"#
    return [.reasoning(.init(segments: [], signature: Data((ServerBlock.mark + json).utf8)))]
}

@Test func aProviderThatSearchesItselfCountsOnlyTheCoreToolsAndTheOnesASearchFound() {
    let (files, mail, notify) = (Heavy(name: "files"), Heavy(name: "mail"), Heavy(name: "notify"))
    let all: [any Tool] = [files, mail, notify]
    let own = TranscriptTokens(deferring: true)
    #expect(own.estimate([], all) == TranscriptTokens().estimate([], [files]), "deferred tools are outside the context until a search finds them")
    #expect(own.estimate(found("mail"), all) == TranscriptTokens().estimate([], [files, mail]), "a found one counts, the other still does not")
    #expect(TranscriptTokens().estimate([], all) > 2 * own.estimate([], all), "any other provider is sent every tool")
}
