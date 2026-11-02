import Dispatch
import Foundation
import MLX
import os
import RHome
import RTools
import Tokenizers

/// EmbeddingGemma 2 for the file index: DigUp's model and prompts, run on MLX (4-bit text tower, 768 wide, cut to 256 and renormalized).
/// The model loads on first use, only when free memory leaves the chat model its headroom, and goes again after `idle` seconds or a memory warning.
public actor EmbeddingGemma: EntryEmbedder {
    /// Resident weights plus activations for a batch.
    static let loadedBytes: Int64 = 400_000_000
    /// File names and queries are a few words, so a prompt rarely reaches this; a long one is cut to `bos`, 94 tokens, `eos`.
    static let maxTokens = 96
    static let batch = 32
    /// A change to anything that changes the vectors (tokenizing, prompts, width, weights) is a new number here.
    static let vectorVersion = 1

    public nonisolated let dimensions = 256
    public nonisolated var signature: String { "google/embeddinggemma-2@\(EmbeddingGemmaInstall.revision.prefix(7)) mlx-4bit d\(dimensions) v\(Self.vectorVersion)" }

    private let directory: URL
    private let availableMemory: @Sendable () -> Int64
    private let idle: Duration
    private var loaded: (network: EmbeddingGemmaNetwork, tokenizer: any Tokenizer)?
    private var idleTask: Task<Void, Never>?
    private var pressure: (any DispatchSourceMemoryPressure)?
    /// Loaded embedders, so a chat model that needs their memory can ask for it back.
    private static let resident = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: EmbeddingGemma]())

    public init(directory: URL, idleSeconds: Int = 90, availableMemory: @escaping @Sendable () -> Int64 = SystemMemory.availableBytes) {
        self.directory = directory
        idle = .seconds(idleSeconds)
        self.availableMemory = availableMemory
    }

    public static func standard(home: RickHome = RickHome.resolved()) -> EmbeddingGemma {
        EmbeddingGemma(directory: home.models.appendingPathComponent("embeddinggemma-2-text-4bit", isDirectory: true))
    }

    public func install() async throws { try await EmbeddingGemmaInstall.install(into: directory) }

    public func embed(_ texts: [String], as role: EmbeddingRole) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        let (network, tokenizer) = try await model()
        idleTask?.cancel()
        defer { scheduleUnload() }
        let ids = texts.map { Self.tokens(for: $0, as: role, tokenizer: tokenizer) }
        // Sorted by length, so a batch carries little padding.
        let order = ids.indices.sorted { ids[$0].count < ids[$1].count }
        var vectors = [[Float]](repeating: [], count: texts.count)
        for start in stride(from: 0, to: order.count, by: Self.batch) {
            try Task.checkCancellation()
            let slice = Array(order[start..<min(start + Self.batch, order.count)])
            for (position, vector) in network.embed(slice.map { ids[$0] }).enumerated() { vectors[slice[position]] = truncated(vector) }
        }
        return vectors
    }

    public func unload() {
        idleTask?.cancel()
        pressure?.cancel()
        pressure = nil
        guard loaded != nil else { return }
        loaded = nil
        Self.resident.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(self)) }
        Memory.clearCache()
    }

    /// Unloads every loaded embedder. True when there was one, so the caller knows memory came back.
    static func unloadAll() async -> Bool {
        let held = Self.resident.withLock { Array($0.values) }
        for embedder in held { await embedder.unload() }
        return !held.isEmpty
    }

    /// `bos`, the prompt, `eos`: the tokenizer's template adds both, and a cut keeps the closing `eos` as the reference's truncation does.
    static func tokens(for text: String, as role: EmbeddingRole, tokenizer: any Tokenizer) -> [Int32] {
        let prompt = role == .query ? "task: search result | query: \(text)" : "title: none | text: \(text)"
        let tokens = tokenizer.encode(text: prompt).map(Int32.init)
        return tokens.count > maxTokens ? Array(tokens.prefix(maxTokens - 1)) + [Int32(tokenizer.eosTokenId ?? 1)] : tokens
    }

    private func truncated(_ vector: [Float]) -> [Float] {
        let cut = Array(vector.prefix(dimensions))
        let norm = max(cut.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        return cut.map { $0 / norm }
    }

    private func model() async throws -> (network: EmbeddingGemmaNetwork, tokenizer: any Tokenizer) {
        if let loaded { return loaded }
        guard EmbeddingGemmaInstall.isInstalled(directory) else { throw EmbedderError.notInstalled }
        guard availableMemory() >= Self.loadedBytes + ModelSelection.headroomBytes else { throw EmbedderError.unavailable("Not enough free memory for the file search model.") }
        do {
            let network = try EmbeddingGemmaNetwork(folder: directory)
            let tokenizer = try await AutoTokenizer.from(modelFolder: directory)
            loaded = (network, tokenizer)
            Self.resident.withLock { $0[ObjectIdentifier(self)] = self }
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in Task { await self?.unload() } }
            source.resume()
            pressure = source
            return (network, tokenizer)
        } catch {
            throw EmbedderError.unavailable("The file search model did not load: \(error.localizedDescription)")
        }
    }

    private func scheduleUnload() {
        idleTask = Task { [idle] in
            try? await Task.sleep(for: idle)
            guard !Task.isCancelled else { return }
            unload()
        }
    }
}
