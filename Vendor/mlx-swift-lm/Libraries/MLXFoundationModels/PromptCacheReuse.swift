// Rick fork addition: keeps the KV cache of a conversation prefix between respond() calls.

#if FoundationModelsIntegration
#if canImport(FoundationModels, _version: 2)

import Foundation
import MLX
import MLXLMCommon
import os

/// Number of leading tokens two prompts share. O(min(a.count, b.count)).
func commonPrefixLength(_ a: [Int], _ b: [Int]) -> Int {
    var i = 0
    while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
    return i
}

/// How one prompt relates to the cached prefix. Pure, so the whole decision table is unit testable.
struct PromptCachePlan: Equatable {
    /// Cached tokens kept as they are. Zero builds the cache from scratch.
    let reused: Int
    /// Prompt tokens the cache holds after this call: everything before the latest user message.
    let boundary: Int

    /// `nil` when nothing is worth caching: no boundary, or no token left to generate from.
    /// A cached prefix is kept only when the prompt starts with all of it, because KV rows cannot be
    /// rewound exactly once a sliding-window layer has wrapped. O(min(ledger, prompt)).
    init?(ledger: [Int], prompt: [Int], boundary: Int) {
        guard boundary > 0, boundary < prompt.count else { return nil }
        let keeps =
            !ledger.isEmpty && ledger.count <= boundary
            && commonPrefixLength(ledger, prompt) == ledger.count
        self.reused = keeps ? ledger.count : 0
        self.boundary = boundary
    }
}

/// The one retained cache. Process-global like `ModelCache`, and emptied by it on every eviction.
final class PromptCacheStore: @unchecked Sendable {
    static let shared = PromptCacheStore()

    struct Entry {
        let modelID: String
        let modelIdentity: ObjectIdentifier
        /// Exactly the tokens `caches` represents.
        let tokens: [Int]
        let caches: [KVCache]

        /// Allocated, not logical, bytes: buffers are rounded up to the cache step.
        var bytes: Int { caches.reduce(0) { $0 + $1.innerState().reduce(0) { $0 + $1.nbytes } } }
    }

    private struct State {
        var entry: Entry?
        /// Bumped by every invalidation so a call that took the entry cannot put it back afterwards.
        var epoch = 0
        var admit: (@Sendable (_ tokenCount: Int, _ byteCount: Int) -> Bool)?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var isEnabled: Bool { state.withLockUnchecked { $0.admit != nil } }

    func setAdmission(_ admit: (@Sendable (_ tokenCount: Int, _ byteCount: Int) -> Bool)?) {
        state.withLockUnchecked {
            $0.admit = admit
            if admit == nil { $0.entry = nil; $0.epoch += 1 }
        }
    }

    /// Removes the entry whether or not it matches, so at most one cache exists and a mismatch frees it.
    func take(modelID: String, identity: ObjectIdentifier) -> (entry: Entry?, epoch: Int) {
        state.withLockUnchecked { state in
            defer { state.entry = nil }
            let match = state.entry.flatMap { $0.modelID == modelID && $0.modelIdentity == identity ? $0 : nil }
            return (match, state.epoch)
        }
    }

    func put(_ entry: Entry, epoch: Int) {
        state.withLockUnchecked { state in
            guard state.epoch == epoch, state.admit?(entry.tokens.count, entry.bytes) == true else { return }
            state.entry = entry
        }
    }

    func invalidate() {
        state.withLockUnchecked { $0.entry = nil; $0.epoch += 1 }
    }

    var footprint: (tokens: Int, bytes: Int)? {
        state.withLockUnchecked { $0.entry.map { ($0.tokens.count, $0.bytes) } }
    }
}

/// A prompt cache checked out for one generation. It returns to the store only through `finish()`,
/// so a cancelled or failed generation leaves nothing behind.
final class PromptCacheLease {
    let plan: PromptCachePlan
    let caches: [KVCache]
    /// The prompt tokens the generation must still prefill.
    let suffix: LMInput

    private let ledger: [Int]
    private let snapshot: [KVCache?]
    private let modelID: String
    private let modelIdentity: ObjectIdentifier
    private let epoch: Int

    fileprivate init(
        plan: PromptCachePlan, caches: [KVCache], snapshot: [KVCache?], suffix: LMInput,
        ledger: [Int], modelID: String, modelIdentity: ObjectIdentifier, epoch: Int
    ) {
        self.plan = plan
        self.caches = caches
        self.snapshot = snapshot
        self.suffix = suffix
        self.ledger = ledger
        self.modelID = modelID
        self.modelIdentity = modelIdentity
        self.epoch = epoch
    }

    /// Prompt and cached token counts for usage reporting, which the narrowed generation cannot see.
    static func counts(_ info: GenerateCompletionInfo, _ lease: PromptCacheLease?) -> (total: Int, cached: Int) {
        (
            info.totalPromptTokenCount + (lease?.plan.boundary ?? 0),
            info.cachedPromptTokenCount + (lease?.plan.reused ?? 0)
        )
    }

    /// Call only after the generation task has finished. Rewinds the generated tokens, then stores the cache.
    func finish() {
        guard !Task.isCancelled, let total = caches.first?.offset, total >= plan.boundary,
            caches.allSatisfy({ $0.offset == total })
        else { return }
        var rewound = caches
        for index in caches.indices {
            if let saved = snapshot[index] {
                rewound[index] = saved
            } else if caches[index].trim(total - plan.boundary) != total - plan.boundary {
                return
            }
        }
        PromptCacheStore.shared.put(
            .init(modelID: modelID, modelIdentity: modelIdentity, tokens: ledger, caches: rewound),
            epoch: epoch)
    }
}

/// What a generation path knows about its prompt, enough to lease the cache for it.
struct PromptReuse {
    /// Gemma 4 is the only family verified: its text prepare consumes the whole prompt, ignores the all-ones
    /// attention mask the processor attaches, and carries no model state.
    static let supportedModelTypes: Set<String> = ["gemma4"]

    let messages: [Chat.Message]
    let modelID: String
    let modelType: String
    /// Renders a shorter chat exactly as this path renders the full one.
    let render: ([Chat.Message]) async throws -> LMInput

    /// `nil` means generate without a cache. Every `nil` leaves the store empty.
    func lease(
        for input: LMInput, context: ModelContext, parameters: GenerateParameters
    ) async throws -> PromptCacheLease? {
        let store = PromptCacheStore.shared
        guard store.isEnabled else { return nil }
        guard Self.supportedModelTypes.contains(modelType),
            input.image == nil, input.video == nil, input.audio == nil,
            let lastUser = messages.lastIndex(where: { $0.role == .user }), lastUser > 0
        else {
            store.invalidate()
            return nil
        }

        let identity = ObjectIdentifier(context.model)
        let prompt = input.text.tokens.asArray(Int.self)
        let head: [Int]
        do {
            head = try await render(Array(messages[..<lastUser])).text.tokens.asArray(Int.self)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            store.invalidate()
            return nil
        }
        let taken = store.take(modelID: modelID, identity: identity)
        var held = taken.entry
        let epoch = taken.epoch
        guard let plan = PromptCachePlan(
            ledger: held?.tokens ?? [], prompt: prompt, boundary: commonPrefixLength(head, prompt))
        else { return nil }

        // A mismatched entry is released before the replacement is allocated.
        let caches = plan.reused > 0 ? held!.caches : try context.model.newCache(parameters: parameters)
        held = nil
        guard caches.allSatisfy({ type(of: $0) == KVCacheSimple.self || type(of: $0) == RotatingKVCache.self })
        else { return nil }

        if plan.reused < plan.boundary {
            let gap = LMInput(tokens: MLXArray(Array(prompt[plan.reused..<plan.boundary])))
            guard case .logits = try context.model.prepare(
                gap, cache: caches, state: nil, prefill: parameters.prefill)
            else { return nil }
            eval(caches.flatMap { $0.innerState() })
        }
        guard caches.allSatisfy({ $0.offset == plan.boundary }) else { return nil }

        return PromptCacheLease(
            plan: plan, caches: caches,
            snapshot: caches.map { type(of: $0) == KVCacheSimple.self ? nil : $0.copy() },
            suffix: LMInput(tokens: MLXArray(Array(prompt[plan.boundary...]))),
            ledger: Array(prompt[..<plan.boundary]), modelID: modelID, modelIdentity: identity, epoch: epoch)
    }
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
extension MLXLanguageModel {
    /// Turns prompt-cache reuse on, or off with `nil`. Off by default, which leaves `respond()` as upstream.
    ///
    /// `admit` is asked, after a reply, whether the cache for `tokenCount` prompt tokens occupying `byteCount`
    /// bytes of GPU memory may stay resident. Declining frees it. Only the cache of the latest conversation
    /// prefix is kept, and only for Gemma 4 text prompts without media.
    public static func setPromptCacheAdmission(
        _ admit: (@Sendable (_ tokenCount: Int, _ byteCount: Int) -> Bool)?
    ) {
        PromptCacheStore.shared.setAdmission(admit)
    }

    /// Frees the retained prompt cache. Weights stay loaded.
    public static func dropPromptCache() {
        PromptCacheStore.shared.invalidate()
    }

    /// Tokens and GPU bytes of the retained prompt cache, or `nil` when none is held.
    public static var promptCacheFootprint: (tokens: Int, bytes: Int)? {
        PromptCacheStore.shared.footprint
    }
}

#endif  // canImport(FoundationModels)
#endif  // FoundationModelsIntegration
