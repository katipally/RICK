#if FoundationModelsIntegration
#if canImport(FoundationModels, _version: 2)

import MLX
import MLXLMCommon

/// Bans `tokens` for the first sampled token only.
///
/// A reply that follows a tool result must say something. Gemma 4 E2B 4-bit puts 0.82 to 0.92 of the
/// first-token probability on `<eos>` after some system prompts (the same in mlx-lm), which ends the turn with no text.
struct FirstTokenBan: LogitProcessor {
    private let tokens: MLXArray
    private var sampled = false

    init(tokens: Set<Int>) {
        self.tokens = MLXArray(tokens.map(Int32.init))[.newAxis, 0...]
    }

    mutating func prompt(_ prompt: MLXArray) {}

    func process(logits: MLXArray) -> MLXArray {
        guard !sampled, tokens.size > 0 else { return logits }
        return putAlong(logits, tokens, values: MLXArray(-Float.infinity).asType(logits.dtype), axis: -1)
    }

    mutating func didSample(token: MLXArray) { sampled = true }
}

#endif  // canImport(FoundationModels)
#endif  // FoundationModelsIntegration
