import Foundation
import FoundationModels
import MLXFoundationModels
import MLXLMCommon
import Testing
@testable import RModels

private let memory: @Sendable () -> Int64 = { 16_000_000_000 }

private func temporaryFolders(downloaded: [ModelSpec]) throws -> (ModelFolders, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-runtime-\(UUID().uuidString)", isDirectory: true)
    let folders = ModelFolders(root: root)
    for spec in downloaded {
        let folder = try #require(folders.directory(for: spec))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
        try Data([7]).write(to: folder.appendingPathComponent("model.safetensors"))
    }
    return (folders, root)
}

/// A loaded model that never starts MLX: the struct only holds closures until it is asked to generate.
private func stubLoaded(_ spec: ModelSpec) -> MLXBackend.Loaded {
    let model = MLXLanguageModel(configuration: ModelConfiguration(id: spec.huggingFaceID ?? "stub"), weightsLocation: { _ in URL(fileURLWithPath: "/") },
        load: { _, _ in throw ModelError.notDownloaded(spec.displayName) })
    return MLXBackend.Loaded(model: model) { _, _ in 0 }
}

private final class LoadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    func record(_ id: String) { lock.withLock { ids.append(id) } }
    var loads: [String] { lock.withLock { ids } }
}

@Test func emptyModelsFolderAnswersWithAppleAndSaysWhy() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { _, _ in throw ModelError.notDownloaded("never loaded") }
    let activation = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.apple)
    #expect(activation.choice.banner == "Answering with \(ModelCatalog.apple.displayName). \(ModelCatalog.standard.displayName) isn’t downloaded yet.")
}

@Test func failedLoadFallsBackToAppleAndIsNotRetriedUntilCleared() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in
        log.record(spec.id)
        throw ModelError.incomplete("model.safetensors")
    }
    let activation = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.apple)
    guard case .loadFailed? = activation.choice.problem else { Issue.record("Expected a load failure"); return }
    #expect(activation.choice.banner?.contains("couldn’t load") == true)
    #expect(await runtime.loadedModelID == nil)

    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(log.loads == [ModelCatalog.standard.id])
    await runtime.clearFailures()
    #expect(await runtime.choice(for: ModelCatalog.standard).spec == ModelCatalog.standard)
}

@Test func stoppingDuringALoadIsNotRecordedAsAFailure() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in
        log.record(spec.id)
        if log.loads.count == 1 { try await Task.sleep(for: .seconds(60)) }
        return stubLoaded(spec)
    }
    let stopped = Task { await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1) }
    while log.loads.isEmpty { await Task.yield() }
    stopped.cancel()
    let activation = await stopped.value
    await runtime.finish()
    #expect(activation.choice.problem == nil && activation.choice.banner == nil)
    #expect(await runtime.choice(for: ModelCatalog.standard).problem == nil)

    let retry = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(retry.choice.spec == ModelCatalog.standard && retry.choice.problem == nil)
    #expect(log.loads.count == 2)
    await runtime.unload()
}

@Test func onlyOneModelStaysLoadedAndRepeatUseReusesIt() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }

    let first = await runtime.activate(requested: ModelCatalog.standard, contextTokens: 4_096, idleMinutes: 1)
    await runtime.finish()
    #expect(first.choice.problem == nil && first.backend.contextSize == 4_096)
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(log.loads == [ModelCatalog.standard.id])

    let deep = await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(deep.choice.spec == ModelCatalog.gemmaE4B && deep.backend.contextSize == 16_384)
    #expect(await runtime.loadedModelID == ModelCatalog.gemmaE4B.id)
    #expect(log.loads == [ModelCatalog.standard.id, ModelCatalog.gemmaE4B.id])

    await runtime.unload(ModelCatalog.standard)
    #expect(await runtime.loadedModelID == ModelCatalog.gemmaE4B.id)
    await runtime.unload()
    #expect(await runtime.loadedModelID == nil)
}

@Test func unloadingAModelMidReplyIsRefusedUntilTheReplyEnds() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    #expect(await runtime.unload(ModelCatalog.standard) == false)
    #expect(await runtime.loadedModelID == ModelCatalog.standard.id)
    #expect(await runtime.unload(ModelCatalog.gemmaE4B))
    await runtime.finish()
    #expect(await runtime.unload(ModelCatalog.standard))
    #expect(await runtime.loadedModelID == nil)
    #expect(ModelError.inUse("Gemma").errorDescription?.contains("Gemma") == true)
}

@Test func modelIsSkippedForAppleWhenMemoryIsShort() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: { 6_000_000_000 }) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    let activation = await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.apple && activation.choice.problem == .lowMemory)
    #expect(log.loads.isEmpty)
    await runtime.unload()
}

@Test func missingModelNeverLoadsOrDownloads() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-runtime-\(UUID().uuidString)", isDirectory: true)
    let log = LoadLog()
    let runtime = ModelRuntime(folders: ModelFolders(root: root), availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    let activation = await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.apple && activation.choice.offeredDownload == ModelCatalog.gemmaE4B)
    #expect(log.loads.isEmpty && !FileManager.default.fileExists(atPath: root.path))
}

private final class Memory: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64
    init(_ bytes: Int64) { self.bytes = bytes }
    var value: Int64 { get { lock.withLock { bytes } } set { lock.withLock { bytes = newValue } } }
}

@Test func loadedModelIsNotDroppedForTheMemoryItOccupies() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let free = Memory(16_000_000_000)
    let runtime = ModelRuntime(folders: folders, availableMemory: { free.value }) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    free.value = 3_000_000_000
    let again = await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(again.choice.spec == ModelCatalog.gemmaE4B && again.choice.problem == nil)
    #expect(log.loads == [ModelCatalog.gemmaE4B.id])
    await runtime.unload()
}

@Test func choiceDuringALoadCountsTheLoadingModelAsResident() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let free = Memory(16_000_000_000)
    let loading = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: { free.value }) { spec, _ in
        loading.record(spec.id)
        // Loading the weights has already taken the memory the status poll would see.
        free.value = 3_000_000_000
        try await Task.sleep(for: .milliseconds(200))
        return stubLoaded(spec)
    }
    let activation = Task { await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1) }
    while loading.loads.isEmpty { await Task.yield() }
    let midLoad = await runtime.choice(for: ModelCatalog.gemmaE4B)
    #expect(midLoad.spec == ModelCatalog.gemmaE4B && midLoad.problem == nil)
    let done = await activation.value
    await runtime.finish()
    #expect(done.choice.spec == ModelCatalog.gemmaE4B && done.choice.problem == nil)
    #expect(await runtime.choice(for: ModelCatalog.gemmaE4B).problem == nil)
    await runtime.unload()
    #expect(await runtime.choice(for: ModelCatalog.gemmaE4B).problem == .lowMemory)
}

@Test func prewarmNeverEvictsAModelInUseAndSkipsOneAlreadyLoaded() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.prewarm(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1)
    #expect(await runtime.loadedModelID == ModelCatalog.standard.id && log.loads == [ModelCatalog.standard.id])
    await runtime.finish()
    await runtime.prewarm(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    #expect(log.loads == [ModelCatalog.standard.id])
    await runtime.unload()
}

@Test func hugeIdleSettingDoesNotOverflow() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    let activation = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: Int.max)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.standard)
    await runtime.unload()
}

@Test func switchingModelsWaitsForTheActiveReply() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.gemmaE4B])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in
        log.record(spec.id)
        return stubLoaded(spec)
    }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    let next = Task { await runtime.activate(requested: ModelCatalog.gemmaE4B, contextTokens: nil, idleMinutes: 1) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await runtime.loadedModelID == ModelCatalog.standard.id)
    #expect(log.loads == [ModelCatalog.standard.id])
    await runtime.finish()
    let activation = await next.value
    #expect(activation.choice.spec == ModelCatalog.gemmaE4B)
    await runtime.finish()
    await runtime.unload()
}

@Test func everyWaiterForIdleResumesOnce() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    let resumed = LoadLog()
    for name in ["first", "second"] { Task { await runtime.waitForIdle(); resumed.record(name) } }
    try await Task.sleep(for: .milliseconds(100))
    #expect(resumed.loads.isEmpty)
    await runtime.finish()
    for _ in 0..<200 where resumed.loads.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(resumed.loads.sorted() == ["first", "second"])
    await runtime.unload()
}

@Test func globalUnloadDefersUntilTheActiveReplyEnds() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.unload()
    #expect(await runtime.loadedModelID == ModelCatalog.standard.id)
    await runtime.finish()
    // Explicitly await the deferred unload's lock so this check has no timing dependency.
    await runtime.unload()
    #expect(await runtime.loadedModelID == nil)
}

@Test func samplingDefaultsFollowTheActivatedModel() async throws {
    let specs = [ModelCatalog.standard, ModelCatalog.gemmaE2B, ModelCatalog.gemmaE4B]
    let (folders, root) = try temporaryFolders(downloaded: specs)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    for spec in specs {
        let activation = await runtime.activate(requested: spec, contextTokens: nil, idleMinutes: 1)
        #expect(activation.choice.spec == spec)
        #expect(activation.backend.generationOptions.temperature == spec.temperature)
        #expect(activation.backend.generationOptions.samplingMode == .random(probabilityThreshold: 0.95))
        await runtime.finish()
    }
    await runtime.unload()
}

@Test func oversizedContextFallsBackBeforeLoadingWeights() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: { 6_000_000_000 }) { spec, _ in
        log.record(spec.id)
        return stubLoaded(spec)
    }
    let large = await runtime.activate(requested: ModelCatalog.standard, contextTokens: 65_536, idleMinutes: 1)
    #expect(large.choice.spec == ModelCatalog.apple && large.choice.problem == .lowMemory)
    #expect(log.loads.isEmpty)
    await runtime.finish()
    let normal = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    #expect(normal.choice.spec == ModelCatalog.standard && normal.choice.problem == nil)
    await runtime.finish()
    await runtime.unload()
}
