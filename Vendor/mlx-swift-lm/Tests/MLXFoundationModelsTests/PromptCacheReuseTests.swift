// Rick fork addition.

import Foundation
import MLXLMCommon
import Testing

@testable import MLXFoundationModels

#if FoundationModelsIntegration && canImport(FoundationModels, _version: 2)

@Suite("Prompt cache plan")
struct PromptCachePlanTests {
    @Test func prefixLengthStopsAtTheFirstDifference() {
        #expect(commonPrefixLength([], [1, 2]) == 0)
        #expect(commonPrefixLength([1, 2, 3], [1, 2, 3]) == 3)
        #expect(commonPrefixLength([1, 2, 3], [1, 2]) == 2)
        #expect(commonPrefixLength([1, 9, 3], [1, 2, 3]) == 1)
    }

    @Test func extendingTheLedgerReusesAllOfIt() {
        let plan = PromptCachePlan(ledger: [1, 2, 3], prompt: [1, 2, 3, 4, 5, 6], boundary: 5)
        #expect(plan?.reused == 3 && plan?.boundary == 5)
    }

    @Test func aToolRoundReusesTheWholeLedger() {
        #expect(PromptCachePlan(ledger: [1, 2, 3], prompt: [1, 2, 3, 4, 5], boundary: 3)?.reused == 3)
    }

    @Test func aChangedMiddleRebuilds() {
        // Trimmed history, an edited message or a changed tool list all end up here.
        #expect(PromptCachePlan(ledger: [1, 2, 3], prompt: [1, 9, 3, 4, 5], boundary: 4)?.reused == 0)
        #expect(PromptCachePlan(ledger: [1, 2, 3], prompt: [2, 3, 4, 5], boundary: 3)?.reused == 0)
    }

    @Test func aLedgerPastTheBoundaryRebuildsBecauseItCannotBeRewound() {
        #expect(PromptCachePlan(ledger: [1, 2, 3, 4], prompt: [1, 2, 3, 4, 5], boundary: 3)?.reused == 0)
    }

    @Test func noLedgerBuildsFromScratch() {
        #expect(PromptCachePlan(ledger: [], prompt: [1, 2, 3], boundary: 2)?.reused == 0)
    }

    @Test func nothingToCacheOrNothingToGenerateFromGivesNoPlan() {
        #expect(PromptCachePlan(ledger: [], prompt: [1, 2, 3], boundary: 0) == nil)
        #expect(PromptCachePlan(ledger: [], prompt: [1, 2, 3], boundary: 3) == nil)
        #expect(PromptCachePlan(ledger: [1, 2, 3], prompt: [1, 2, 3], boundary: 3) == nil)
    }
}

@Suite("Prompt cache store", .serialized)
struct PromptCacheStoreTests {
    private static let anchor = NSObject()
    private let identity = ObjectIdentifier(PromptCacheStoreTests.anchor)

    private func entry(_ model: String = "m", tokens: [Int] = [1, 2, 3]) -> PromptCacheStore.Entry {
        .init(modelID: model, modelIdentity: identity, tokens: tokens, caches: [KVCacheSimple()])
    }

    private func store(admit: (@Sendable (Int, Int) -> Bool)? = { _, _ in true }) -> PromptCacheStore {
        let store = PromptCacheStore()
        store.setAdmission(admit)
        return store
    }

    @Test func offByDefault() {
        let store = PromptCacheStore()
        #expect(!store.isEnabled)
        store.put(entry(), epoch: 0)
        #expect(store.footprint == nil)
    }

    @Test func takeHandsOverTheOnlyEntry() {
        let store = store()
        store.put(entry(), epoch: 0)
        #expect(store.footprint?.tokens == 3)
        #expect(store.take(modelID: "m", identity: identity).entry?.tokens == [1, 2, 3])
        #expect(store.footprint == nil)
    }

    @Test func anotherModelNeverSeesTheEntryAndFreesIt() {
        let store = store()
        store.put(entry("a"), epoch: 0)
        #expect(store.take(modelID: "b", identity: identity).entry == nil)
        #expect(store.footprint == nil)
    }

    @Test func aReloadedModelInstanceNeverSeesTheEntry() {
        let store = store()
        store.put(entry(), epoch: 0)
        #expect(store.take(modelID: "m", identity: ObjectIdentifier(NSObject())).entry == nil)
    }

    @Test func declinedCachesAreNotKept() {
        let store = store(admit: { tokens, _ in tokens < 3 })
        store.put(entry(), epoch: 0)
        #expect(store.footprint == nil)
    }

    @Test func aGenerationThatStartedBeforeAnEvictionCannotPutItsCacheBack() {
        let store = store()
        let taken = store.take(modelID: "m", identity: identity)
        store.invalidate()
        store.put(entry(), epoch: taken.epoch)
        #expect(store.footprint == nil)
        store.put(entry(), epoch: store.take(modelID: "m", identity: identity).epoch)
        #expect(store.footprint != nil)
    }

    @Test func turningTheFeatureOffFreesTheEntry() {
        let store = store()
        store.put(entry(), epoch: 0)
        store.setAdmission(nil)
        #expect(store.footprint == nil)
    }
}

extension FoundationModelsCacheTests {
    @Suite("Prompt cache eviction")
    struct PromptCacheEviction {
        @Test func evictingModelsFreesThePromptCache() async {
            guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) else { return }
            let anchor = NSObject()
            let entry = PromptCacheStore.Entry(
                modelID: "m", modelIdentity: ObjectIdentifier(anchor), tokens: [1], caches: [KVCacheSimple()])
            MLXLanguageModel.setPromptCacheAdmission { _, _ in true }
            defer { MLXLanguageModel.setPromptCacheAdmission(nil) }

            PromptCacheStore.shared.put(entry, epoch: PromptCacheStore.shared.take(modelID: "m", identity: entry.modelIdentity).epoch)
            #expect(MLXLanguageModel.promptCacheFootprint != nil)
            await MLXLanguageModel.evictAll()
            #expect(MLXLanguageModel.promptCacheFootprint == nil)

            PromptCacheStore.shared.put(entry, epoch: PromptCacheStore.shared.take(modelID: "m", identity: entry.modelIdentity).epoch)
            let model = MLXLanguageModel(
                configuration: ModelConfiguration(id: "m"), capabilities: [],
                weightsLocation: { _ in URL(fileURLWithPath: "/") }, load: { _, _ in throw CancellationError() })
            await model.evict()
            #expect(MLXLanguageModel.promptCacheFootprint == nil)

            PromptCacheStore.shared.put(entry, epoch: PromptCacheStore.shared.take(modelID: "m", identity: entry.modelIdentity).epoch)
            MLXLanguageModel.dropPromptCache()
            #expect(MLXLanguageModel.promptCacheFootprint == nil)
        }
    }
}

#endif
