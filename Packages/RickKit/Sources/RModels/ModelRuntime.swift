import Dispatch
import Foundation
import FoundationModels
import MLXFoundationModels
import RChat
import RHome
import Synchronization

/// Owns the one loaded MLX model: loads it on demand, picks fallbacks, and releases it when idle or when memory runs short.
public actor ModelRuntime {
    public struct Activation: Sendable {
        public let choice: ModelChoice
        public let backend: LocalBackend
    }

    private let folders: ModelFolders
    private let availableMemory: @Sendable () -> Int64
    private let loadModel: @Sendable (ModelSpec, URL) async throws -> MLXBackend.Loaded
    private var loaded: (id: String, model: MLXBackend.Loaded)?
    private var loadingID: String?
    private var failures: [String: String] = [:]
    private let activeTurns = Mutex(0)
    private var inUse: Int {
        get { activeTurns.withLock { $0 } }
        set { activeTurns.withLock { $0 = newValue } }
    }
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var idleLimit = Duration.seconds(600)
    private var idleTask: Task<Void, Never>?
    private var pressure: (any DispatchSourceMemoryPressure)?
    private var releaseWhenIdle = false
    private var lastPressure: ContinuousClock.Instant?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(folders: ModelFolders) { self.init(folders: folders, availableMemory: SystemMemory.availableBytes, load: MLXBackend.load) }

    /// Tests swap the load step, which would otherwise start MLX and need the GPU library.
    init(folders: ModelFolders, availableMemory: @escaping @Sendable () -> Int64, load: @escaping @Sendable (ModelSpec, URL) async throws -> MLXBackend.Loaded) {
        self.folders = folders; self.availableMemory = availableMemory; loadModel = load
    }

    public var loadedModelID: String? { loaded?.id }

    /// True from `activate` to `finish`, readable from any thread, so background work can stay out of a reply's way.
    public nonisolated var isAnswering: Bool { activeTurns.withLock { $0 > 0 } }

    /// What would answer right now, without loading anything.
    public func choice(for requested: ModelSpec, contextTokens: Int? = nil) -> ModelChoice {
        // A resident model, or one still loading, is already counted out of free memory, and it is evicted before any other loads.
        let resident = (loaded?.id ?? loadingID).flatMap { ModelCatalog.spec(id: $0)?.memoryBytes } ?? 0
        return ModelSelection.choose(requested: requested, isDownloaded: folders.isDownloaded, availableMemory: availableMemory() + resident, failures: failures, contextTokens: contextTokens)
    }

    /// Chooses the best usable model for `requested` and loads it. Pair with `finish()` once the reply ends.
    /// Never downloads: a model that is not on disk falls back instead.
    public func activate(requested: ModelSpec, contextTokens: Int?, idleMinutes: Int) async -> Activation {
        await acquire()
        defer { release() }
        return await activateHoldingLock(requested: requested, contextTokens: contextTokens, idleMinutes: idleMinutes)
    }

    public func waitForIdle() async {
        guard inUse > 0 else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func activateHoldingLock(requested: ModelSpec, contextTokens: Int?, idleMinutes: Int) async -> Activation {
        // Holding the load lock does not mean generation has ended. A second
        // caller must not evict a model still answering for the first caller.
        while inUse > 0, let resident = loaded, choice(for: requested, contextTokens: contextTokens).spec.id != resident.id {
            await waitForIdle()
        }
        inUse += 1
        idleTask?.cancel()
        idleLimit = .seconds(min(max(idleMinutes, 1), 10_080) * 60)
        FoundationChatModel.keepParkedSession(for: idleLimit)
        armPressureSource()
        if Task.isCancelled {
            return Activation(choice: ModelChoice(spec: ModelCatalog.apple, requested: requested, problem: nil), backend: .apple)
        }
        while true {
            let choice = await roomyChoice(for: requested, contextTokens: contextTokens)
            guard let context = ModelCatalog.contextTokens(for: choice.spec, override: contextTokens), let directory = folders.directory(for: choice.spec) else {
                return Activation(choice: choice, backend: .apple)
            }
            do {
                if loaded?.id != choice.spec.id {
                    await unloadNow()
                    loadingID = choice.spec.id
                    defer { loadingID = nil }
                    loaded = (choice.spec.id, try await loadModel(choice.spec, directory))
                    armPressureSource()
                }
                return Activation(choice: choice, backend: loaded!.model.backend(contextSize: context, spec: choice.spec))
            } catch {
                // Stop during a load says nothing about the model; the caller sees its own task is cancelled.
                if error is CancellationError || Task.isCancelled {
                    return Activation(choice: ModelChoice(spec: ModelCatalog.apple, requested: requested, problem: nil), backend: .apple)
                }
                RickLog.error("Could not load \(choice.spec.displayName): \(error.localizedDescription)")
                failures[choice.spec.id] = error.localizedDescription
            }
        }
    }

    /// `choice`, after a file search model that is holding memory has given it back when that is what stands between the chat model and a load.
    private func roomyChoice(for requested: ModelSpec, contextTokens: Int?) async -> ModelChoice {
        var choice = choice(for: requested, contextTokens: contextTokens)
        if choice.problem == .lowMemory, await EmbeddingGemma.unloadAll() { choice = self.choice(for: requested, contextTokens: contextTokens) }
        if let shortfall = choice.shortfall {
            RickLog.info("\(requested.displayName) needs \(MemoryShortfall.format(shortfall.needed)), \(MemoryShortfall.format(shortfall.available)) available, using \(choice.spec.displayName)")
        }
        return choice
    }

    /// Loads the model and compiles its GPU kernels ahead of the first message.
    /// Does nothing when the model is already loaded, a reply is using the runtime, memory is short (`choice` falls back
    /// to Apple's), or the system signalled memory pressure in the last ten minutes. It never evicts a model in use.
    public func prewarm(requested: ModelSpec, contextTokens: Int?, idleMinutes: Int) async {
        await acquire()
        defer { release() }
        let spec = choice(for: requested, contextTokens: contextTokens).spec
        guard inUse == 0, spec.isDownloadable, loaded?.id != spec.id, lastPressure.map({ .now - $0 >= .seconds(600) }) ?? true else { return }
        let activation = await activateHoldingLock(requested: requested, contextTokens: contextTokens, idleMinutes: idleMinutes)
        if activation.choice.spec.isDownloadable { LanguageModelSession(model: activation.backend.model).prewarm() }
        finish()
    }

    public func finish() {
        inUse = max(inUse - 1, 0)
        guard inUse == 0 else { return }
        idleWaiters.forEach { $0.resume() }
        idleWaiters = []
        if releaseWhenIdle { Task { await unloadIfIdle() }; return }
        idleTask?.cancel()
        guard loaded != nil else { return }
        let wait = idleLimit
        idleTask = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await unloadIfIdle()
        }
    }

    public func clearFailures() { failures = [:] }

    public func unload() async {
        await acquire()
        defer { release() }
        guard inUse == 0 else { releaseWhenIdle = true; return }
        await unloadNow()
    }

    /// Frees `spec` so its files can be deleted. Refuses while a reply is using it: deleting then would
    /// evict the model mid-reply, and a deferred delete would show a model as gone that still answers.
    /// Returns false when the model was kept; show `ModelError.inUse` and let the user retry.
    @discardableResult
    public func unload(_ spec: ModelSpec) async -> Bool {
        await acquire()
        defer { release() }
        guard loaded?.id == spec.id else { return true }
        guard inUse == 0 else { return false }
        await unloadNow()
        return true
    }

    /// Re-checks `inUse` once the lock is held, so a reply that started in the meantime keeps its model.
    private func unloadIfIdle() async {
        await acquire()
        defer { release() }
        guard inUse == 0 else { return }
        await unloadNow()
    }

    private func unloadNow() async {
        idleTask?.cancel()
        releaseWhenIdle = false
        guard loaded != nil else { return }
        loaded = nil
        await MLXLanguageModel.evictAll()
        RickLog.info("Released the local model")
    }

    /// A reply in flight keeps its weights until it ends, so an early release would free nothing.
    private func handlePressure() async {
        lastPressure = .now
        MLXLanguageModel.dropPromptCache()
        FoundationChatModel.dropParkedSession()
        await acquire()
        defer { release() }
        if inUse > 0 { releaseWhenIdle = true } else { await unloadNow() }
    }

    private func armPressureSource() {
        guard pressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in Task { await self?.handlePressure() } }
        source.resume()
        pressure = source
    }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiters.append($0) } } else { busy = true }
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}
