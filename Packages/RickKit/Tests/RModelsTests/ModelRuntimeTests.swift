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
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }

    let first = await runtime.activate(requested: ModelCatalog.standard, contextTokens: 4_096, idleMinutes: 1)
    await runtime.finish()
    #expect(first.choice.problem == nil && first.backend.contextSize == 4_096)
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(log.loads == [ModelCatalog.standard.id])

    let deep = await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(deep.choice.spec == ModelCatalog.deep && deep.backend.contextSize == 16_384)
    #expect(await runtime.loadedModelID == ModelCatalog.deep.id)
    #expect(log.loads == [ModelCatalog.standard.id, ModelCatalog.deep.id])

    await runtime.unload(ModelCatalog.standard)
    #expect(await runtime.loadedModelID == ModelCatalog.deep.id)
    await runtime.unload()
    #expect(await runtime.loadedModelID == nil)
}

@Test func unloadingAModelMidReplyIsRefusedUntilTheReplyEnds() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    #expect(await runtime.unload(ModelCatalog.standard) == false)
    #expect(await runtime.loadedModelID == ModelCatalog.standard.id)
    #expect(await runtime.unload(ModelCatalog.deep))
    await runtime.finish()
    #expect(await runtime.unload(ModelCatalog.standard))
    #expect(await runtime.loadedModelID == nil)
    #expect(ModelError.inUse("Qwen").errorDescription?.contains("Qwen") == true)
}

@Test func deepModelIsSkippedWhenMemoryIsShort() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: { 3_000_000_000 }) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    let activation = await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.standard && activation.choice.problem == .lowMemory)
    #expect(log.loads == [ModelCatalog.standard.id])
    await runtime.unload()
}

@Test func missingModelNeverLoadsOrDownloads() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-runtime-\(UUID().uuidString)", isDirectory: true)
    let log = LoadLog()
    let runtime = ModelRuntime(folders: ModelFolders(root: root), availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    let activation = await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(activation.choice.spec == ModelCatalog.apple && activation.choice.offeredDownload == ModelCatalog.deep)
    #expect(log.loads.isEmpty && !FileManager.default.fileExists(atPath: root.path))
}

private final class Memory: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64
    init(_ bytes: Int64) { self.bytes = bytes }
    var value: Int64 { get { lock.withLock { bytes } } set { lock.withLock { bytes = newValue } } }
}

@Test func loadedDeepModelIsNotDroppedForTheMemoryItOccupies() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let free = Memory(16_000_000_000)
    let runtime = ModelRuntime(folders: folders, availableMemory: { free.value }) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    free.value = 3_000_000_000
    let again = await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
    await runtime.finish()
    #expect(again.choice.spec == ModelCatalog.deep && again.choice.problem == nil)
    #expect(log.loads == [ModelCatalog.deep.id])
    await runtime.unload()
}

@Test func choiceDuringALoadCountsTheLoadingModelAsResident() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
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
    let activation = Task { await runtime.activate(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1) }
    while loading.loads.isEmpty { await Task.yield() }
    let midLoad = await runtime.choice(for: ModelCatalog.deep)
    #expect(midLoad.spec == ModelCatalog.deep && midLoad.problem == nil)
    let done = await activation.value
    await runtime.finish()
    #expect(done.choice.spec == ModelCatalog.deep && done.choice.problem == nil)
    #expect(await runtime.choice(for: ModelCatalog.deep).problem == nil)
    await runtime.unload()
    #expect(await runtime.choice(for: ModelCatalog.deep).problem == .lowMemory)
}

@Test func prewarmNeverEvictsAModelInUseAndSkipsOneAlreadyLoaded() async throws {
    let (folders, root) = try temporaryFolders(downloaded: [ModelCatalog.standard, ModelCatalog.deep])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = LoadLog()
    let runtime = ModelRuntime(folders: folders, availableMemory: memory) { spec, _ in log.record(spec.id); return stubLoaded(spec) }
    _ = await runtime.activate(requested: ModelCatalog.standard, contextTokens: nil, idleMinutes: 1)
    await runtime.prewarm(requested: ModelCatalog.deep, contextTokens: nil, idleMinutes: 1)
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
