import Foundation
import Testing
@testable import RModels

private let gigabyte: Int64 = 1_000_000_000
private let all: @Sendable (ModelSpec) -> Bool = { _ in true }

@Test func catalogListsTheApprovedModels() {
    #expect(ModelCatalog.all.map(\.id) == ["apple", "gemma4-e2b", "gemma4-e4b"])
    #expect(ModelCatalog.standard == ModelCatalog.gemmaE2B)
    #expect(ModelCatalog.standard.huggingFaceID == "mlx-community/gemma-4-e2b-it-4bit")
    #expect(ModelCatalog.gemmaE4B.huggingFaceID == "mlx-community/gemma-4-e4b-it-4bit")
    #expect(!ModelCatalog.apple.isDownloadable)
    #expect(ModelCatalog.standard.folderName == "mlx-community--gemma-4-e2b-it-4bit")
    #expect(ModelCatalog.all.filter(\.isDownloadable).allSatisfy { $0.capabilities.isSuperset(of: [.toolCalling, .reasoning]) })
}

@Test func settingsChooseTheRequestedModel() {
    #expect(ModelCatalog.requested(model: "apple") == ModelCatalog.apple)
    #expect(ModelCatalog.requested(model: "gemma4-e4b") == ModelCatalog.gemmaE4B)
    #expect(ModelCatalog.requested(model: "typo") == ModelCatalog.standard)
}

@Test func removedQwenIdsFallBackToTheDefault() {
    for id in ["qwen3.5-4b", "qwen3.5-9b", ""] { #expect(ModelCatalog.requested(model: id) == ModelCatalog.standard) }
}

@Test func contextLimitComesFromCatalogUnlessOverridden() {
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: nil) == 16_384)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.gemmaE4B, override: 8_192) == 8_192)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: 10) == 2_048)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: 10_000_000) == 131_072)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.apple, override: 8_192) == nil)
}

@Test func everyDownloadableModelIsMemoryGated() {
    for spec in ModelCatalog.all.filter(\.isDownloadable) {
        let need = spec.memoryBytes + ModelSelection.headroomBytes
        #expect(ModelSelection.fitsInMemory(spec, available: need))
        #expect(!ModelSelection.fitsInMemory(spec, available: need - 1))
    }
    #expect(ModelSelection.fitsInMemory(ModelCatalog.apple, available: 0))
}

@Test func gemmaSelectionUsesItsOwnTemplateAndFallback() {
    for spec in [ModelCatalog.gemmaE2B, ModelCatalog.gemmaE4B] {
        #expect(ModelCatalog.requested(model: spec.id) == spec)
        #expect(spec.extraEOSTokens == ["<turn|>"])
        let ready = ModelSelection.choose(requested: spec, isDownloaded: all, availableMemory: 12 * gigabyte)
        #expect(ready.spec == spec && ready.problem == nil)
        let missing = ModelSelection.choose(requested: spec, isDownloaded: { !$0.isDownloadable }, availableMemory: 12 * gigabyte)
        #expect(missing.spec == ModelCatalog.apple && missing.offeredDownload == spec)
        let lowMemory = ModelSelection.choose(requested: spec, isDownloaded: all, availableMemory: 0)
        #expect(lowMemory.spec == ModelCatalog.apple && lowMemory.problem == .lowMemory)
    }
}

@Test func readyModelIsUsedAsRequested() {
    let choice = ModelSelection.choose(requested: ModelCatalog.gemmaE4B, isDownloaded: all, availableMemory: 12 * gigabyte)
    #expect(choice.spec == ModelCatalog.gemmaE4B)
    #expect(choice.problem == nil && choice.banner == nil)
}

@Test func missingModelFallsBackToAppleAndOffersTheDownload() {
    let choice = ModelSelection.choose(requested: ModelCatalog.standard, isDownloaded: { $0 == ModelCatalog.apple }, availableMemory: 12 * gigabyte)
    #expect(choice.spec == ModelCatalog.apple)
    #expect(choice.problem == .notDownloaded)
    #expect(choice.offeredDownload == ModelCatalog.standard)
    #expect(choice.banner?.contains("Gemma 4 E2B") == true)
}

@Test func lowMemoryBannerNamesTheModelThatAnswersAndWhy() {
    let free: Int64 = 2_800_000_000
    let choice = ModelSelection.choose(requested: ModelCatalog.standard, isDownloaded: all, availableMemory: free)
    let needed = ModelSelection.requiredBytes(ModelCatalog.standard)
    #expect(choice.spec == ModelCatalog.apple && choice.problem == .lowMemory)
    #expect(choice.shortfall == MemoryShortfall(needed: needed, available: free))
    #expect(choice.banner == "Answering with \(ModelCatalog.apple.displayName). Not enough free memory for \(ModelCatalog.standard.displayName): it needs about \(MemoryShortfall.format(needed)), but only \(MemoryShortfall.format(free)) is free.")
}

@Test func availableMemoryIsReadFromTheSystemAndNeverExceedsIt() {
    let available = SystemMemory.availableBytes()
    #expect(available > 0 && available <= Int64(ProcessInfo.processInfo.physicalMemory))
}

@Test func gemmaE2BNeedsItsMeasuredFootprintPlusHalfAGigabyte() {
    #expect(ModelCatalog.gemmaE2B.memoryBytes == 4_700_000_000 && ModelSelection.headroomBytes == 512_000_000)
    #expect(ModelSelection.fitsInMemory(ModelCatalog.gemmaE2B, available: 5_212_000_000))
    #expect(!ModelSelection.fitsInMemory(ModelCatalog.gemmaE2B, available: 5_211_999_999))
}

@Test func failedLoadsAreSkipped() {
    let failed = ModelSelection.choose(requested: ModelCatalog.gemmaE4B, isDownloaded: all, availableMemory: 12 * gigabyte,
        failures: [ModelCatalog.gemmaE4B.id: "out of memory"])
    #expect(failed.spec == ModelCatalog.apple)
    #expect(failed.problem == .loadFailed("out of memory"))
}

@Test func appleIsNeverGatedOrDownloaded() {
    let choice = ModelSelection.choose(requested: ModelCatalog.apple, isDownloaded: { _ in false }, availableMemory: 0)
    #expect(choice.spec == ModelCatalog.apple && choice.problem == nil)
}

@Test func availableMemoryIsReportedByTheSystem() {
    #expect(SystemMemory.availableBytes() > 0)
}
