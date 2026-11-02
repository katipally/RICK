import Foundation
import FoundationModels
import MLXLMCommon
import MLXVLM
import os
import Testing
@testable import RModels

/// One token per character, so counts are exact and easy to compare.
private struct CharacterTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.unicodeScalars.map { Int($0.value) } }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] { [] }
}

@Test func theMLXCountGrowsWithToolCallsToolOutputsAndReasoning() {
    func text(_ content: String) -> [Transcript.Segment] { [.text(.init(content: content))] }
    let base: [Transcript.Entry] = [.prompt(.init(segments: text("hello")))]
    let tokenizer = CharacterTokenizer()
    let before = MLXBackend.tokenCount(base, [], tokenizer: tokenizer)
    let call = Transcript.Entry.toolCalls(.init([.init(id: "1", toolName: "files", arguments: GeneratedContent(properties: ["path": "/tmp/notes.txt"]))]))
    let withCall = MLXBackend.tokenCount(base + [call], [], tokenizer: tokenizer)
    #expect(withCall - before >= MLXBackend.messageOverhead + "files".count + "/tmp/notes.txt".count)
    let output = Transcript.Entry.toolOutput(.init(id: "1", toolName: "files", segments: text(String(repeating: "r", count: 300))))
    #expect(MLXBackend.tokenCount(base + [call, output], [], tokenizer: tokenizer) - withCall == MLXBackend.messageOverhead + 300)
    let reasoning = Transcript.Entry.reasoning(.init(segments: text(String(repeating: "t", count: 50))))
    #expect(MLXBackend.tokenCount(base + [reasoning], [], tokenizer: tokenizer) - before == MLXBackend.messageOverhead + 50)
}

@Test func repeatedContextMeasurementsReuseTokenization() {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let cache = TokenCountCache { text in
        calls.withLock { $0 += 1 }
        return text.utf8.count
    }
    for _ in 0..<20 {
        #expect(cache.count("system instructions") == 19)
        #expect(cache.count("latest message") == 14)
    }
    #expect(calls.withLock { $0 } == 2)
}

@Test func tokenizationCacheIsBoundedAndDoesNotRetainOversizedText() {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let cache = TokenCountCache(maxEntries: 2, maxBytes: 4) { text in
        calls.withLock { $0 += 1 }
        return text.utf8.count
    }
    #expect(cache.count("ab") == 2)
    #expect(cache.count("cd") == 2)
    #expect(cache.count("e") == 1) // Evicts the oldest half, "ab".
    #expect(cache.count("cd") == 2) // Newer entries survive eviction.
    #expect(cache.count("ab") == 2)
    #expect(cache.count("oversized") == 9)
    #expect(cache.count("oversized") == 9)
    #expect(cache.count("ab") == 2)
    #expect(calls.withLock { $0 } == 6)
}

@Test func longContextsMustFitTheirAdditionalMemoryBudget() {
    for spec in ModelCatalog.all.filter(\.isDownloadable) {
        #expect(spec.memoryBytes(contextTokens: nil) == spec.memoryBytes)
        #expect(spec.memoryBytes(contextTokens: 2_048) == spec.memoryBytes)
        let extended = spec.memoryBytes(contextTokens: 65_536)
        #expect(extended > spec.memoryBytes)
        #expect(!ModelSelection.fitsInMemory(spec, available: extended + ModelSelection.headroomBytes - 1, contextTokens: 65_536))
        let fallback = ModelSelection.choose(requested: spec, isDownloaded: { _ in true },
            availableMemory: spec.memoryBytes + ModelSelection.headroomBytes, contextTokens: 65_536)
        #expect(fallback.spec != spec && fallback.problem == .lowMemory)
        #expect(ModelSelection.fitsInMemory(fallback.spec, available: spec.memoryBytes + ModelSelection.headroomBytes, contextTokens: 65_536))
    }
}

@Test func imagesCostWhatTheGemmaProcessorExpandsThemTo() throws {
    // The settings Gemma 4 ships in processor_config.json.
    let json = #"{"processor_class":"Gemma4Processor","image_processor":{"max_soft_tokens":280,"patch_size":16,"pooling_kernel_size":3}}"#
    let processor = try JSONDecoder().decode(Gemma4ProcessorConfiguration.self, from: Data(json.utf8))
    // 48 pixel cells (3 x 3 patches of 16) fit to a 280 soft token budget, plus the begin and end markers.
    #expect(MLXBackend.imageTokenBudget(width: 224, height: 224, processor: processor) == 16 * 16 + 2)
    #expect(MLXBackend.imageTokenBudget(width: 1000, height: 1000, processor: processor) == 16 * 16 + 2)
    #expect(MLXBackend.imageTokenBudget(width: 2048, height: 1024, processor: processor) == 11 * 23 + 2)
    #expect(MLXBackend.imageTokenBudget(width: 1024, height: 2048, processor: processor) == 11 * 23 + 2)
    for (width, height) in [(1, 4000), (4000, 3), (4096, 4096), (7, 7)] {
        #expect(MLXBackend.imageTokenBudget(width: width, height: height, processor: processor) <= 280 + 2)
    }
}
