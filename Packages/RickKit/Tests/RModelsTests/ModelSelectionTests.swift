import Foundation
import Testing
@testable import RModels

private let gigabyte: Int64 = 1_000_000_000
private let all: @Sendable (ModelSpec) -> Bool = { _ in true }

@Test func catalogListsTheApprovedModels() {
    #expect(ModelCatalog.all.map(\.id) == ["apple", "qwen3.5-4b", "qwen3.5-9b"])
    #expect(ModelCatalog.standard.huggingFaceID == "mlx-community/Qwen3.5-4B-4bit")
    #expect(ModelCatalog.deep.huggingFaceID == "mlx-community/Qwen3.5-9B-4bit")
    #expect(ModelCatalog.deep.isDeep && !ModelCatalog.standard.isDeep)
    #expect(!ModelCatalog.apple.isDownloadable)
    #expect(ModelCatalog.standard.folderName == "mlx-community--Qwen3.5-4B-4bit")
    #expect(ModelCatalog.all.filter(\.isDownloadable).allSatisfy { $0.capabilities.isSuperset(of: [.toolCalling, .reasoning]) })
}

@Test func settingsChooseTheRequestedModel() {
    #expect(ModelCatalog.requested(model: "apple", deepMode: false) == ModelCatalog.apple)
    #expect(ModelCatalog.requested(model: "qwen3.5-4b", deepMode: false) == ModelCatalog.standard)
    #expect(ModelCatalog.requested(model: "qwen3.5-4b", deepMode: true) == ModelCatalog.deep)
    #expect(ModelCatalog.requested(model: "apple", deepMode: true) == ModelCatalog.deep)
    #expect(ModelCatalog.requested(model: "typo", deepMode: false) == ModelCatalog.standard)
    #expect(ModelCatalog.requested(model: "qwen3.5-9b", deepMode: false) == ModelCatalog.standard)
}

@Test func contextLimitComesFromCatalogUnlessOverridden() {
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: nil) == 16_384)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.deep, override: 8_192) == 8_192)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: 10) == 2_048)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.standard, override: 10_000_000) == 131_072)
    #expect(ModelCatalog.contextTokens(for: ModelCatalog.apple, override: 8_192) == nil)
}

@Test func onlyTheDeepModelIsMemoryGated() {
    let need = ModelCatalog.deep.memoryBytes + ModelSelection.headroomBytes
    #expect(ModelSelection.fitsInMemory(ModelCatalog.deep, available: need))
    #expect(!ModelSelection.fitsInMemory(ModelCatalog.deep, available: need - 1))
    #expect(ModelSelection.fitsInMemory(ModelCatalog.standard, available: 0))
    #expect(ModelSelection.fitsInMemory(ModelCatalog.apple, available: 0))
}

@Test func readyModelIsUsedAsRequested() {
    let choice = ModelSelection.choose(requested: ModelCatalog.deep, isDownloaded: all, availableMemory: 12 * gigabyte)
    #expect(choice.spec == ModelCatalog.deep)
    #expect(choice.problem == nil && choice.banner == nil)
}

@Test func missingModelFallsBackToAppleAndOffersTheDownload() {
    let choice = ModelSelection.choose(requested: ModelCatalog.standard, isDownloaded: { $0 == ModelCatalog.apple }, availableMemory: 12 * gigabyte)
    #expect(choice.spec == ModelCatalog.apple)
    #expect(choice.problem == .notDownloaded)
    #expect(choice.offeredDownload == ModelCatalog.standard)
    #expect(choice.banner?.contains("Qwen3.5 4B") == true)
}

@Test func deepFallsBackToTheStandardModelBeforeApple() {
    let onlyStandard: (ModelSpec) -> Bool = { $0 != ModelCatalog.deep }
    let missing = ModelSelection.choose(requested: ModelCatalog.deep, isDownloaded: onlyStandard, availableMemory: 12 * gigabyte)
    #expect(missing.spec == ModelCatalog.standard && missing.problem == .notDownloaded && missing.offeredDownload == ModelCatalog.deep)
    let tight = ModelSelection.choose(requested: ModelCatalog.deep, isDownloaded: all, availableMemory: 3 * gigabyte)
    #expect(tight.spec == ModelCatalog.standard && tight.problem == .lowMemory && tight.offeredDownload == nil)
    #expect(tight.banner?.contains("memory") == true)
}

@Test func failedLoadsAreSkipped() {
    let both = ModelSelection.choose(requested: ModelCatalog.deep, isDownloaded: all, availableMemory: 12 * gigabyte,
        failures: [ModelCatalog.deep.id: "out of memory", ModelCatalog.standard.id: "bad weights"])
    #expect(both.spec == ModelCatalog.apple)
    #expect(both.problem == .loadFailed("out of memory"))
    let deepOnly = ModelSelection.choose(requested: ModelCatalog.deep, isDownloaded: all, availableMemory: 12 * gigabyte, failures: [ModelCatalog.deep.id: "x"])
    #expect(deepOnly.spec == ModelCatalog.standard)
}

@Test func appleIsNeverGatedOrDownloaded() {
    let choice = ModelSelection.choose(requested: ModelCatalog.apple, isDownloaded: { _ in false }, availableMemory: 0)
    #expect(choice.spec == ModelCatalog.apple && choice.problem == nil)
}

@Test func availableMemoryIsReportedByTheSystem() {
    #expect(SystemMemory.availableBytes() > 0)
}
