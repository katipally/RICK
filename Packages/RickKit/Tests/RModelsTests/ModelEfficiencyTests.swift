import Foundation
import os
import Testing
@testable import RModels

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
    #expect(cache.count("e") == 1) // Evicts the full cache.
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

@Test func largeImagesReserveMoreContextThanSmallImages() {
    #expect(MLXBackend.imageTokenBudget(width: 224, height: 224) == MLXBackend.imageTokens)
    #expect(MLXBackend.imageTokenBudget(width: 2048, height: 2048) == 5_732)
    #expect(MLXBackend.imageTokenBudget(width: 2048, height: 1024) < MLXBackend.imageTokenBudget(width: 2048, height: 2048))
}
