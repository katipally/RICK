import Foundation
import MLXFoundationModels
import os

/// Decides whether the prompt cache of the latest conversation prefix may stay in memory after a reply.
enum PromptCacheBudget {
    /// KV bytes the selected context window already reserved when the model was admitted.
    private static let reserved = OSAllocatedUnfairLock(initialState: Int64(0))

    static func configure(contextTokens: Int, spec: ModelSpec) {
        reserved.withLock { $0 = Int64(contextTokens) * spec.contextBytesPerToken }
    }

    /// The cache must fit inside the reservation and leave the headroom a model load requires.
    /// `available` is measured with the cache resident, so it is not counted twice.
    static func admits(bytes: Int, reserved: Int64, available: Int64) -> Bool {
        Int64(bytes) <= reserved && available >= ModelSelection.headroomBytes
    }

    static func install() {
        MLXLanguageModel.setPromptCacheAdmission { _, bytes in
            admits(bytes: bytes, reserved: reserved.withLock { $0 }, available: SystemMemory.availableBytes())
        }
    }
}
