// Rick fork addition: counts the prompt tokens a generation request would prefill, without generating.

#if FoundationModelsIntegration
#if canImport(FoundationModels, _version: 2)

import Foundation
import FoundationModels
import MLX
import MLXLMCommon

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
extension MLXLanguageModel {
    /// Tokens `respond()` would prefill for `entries` and `tools`: the same messages, tool specs, chat template and
    /// processor, so tool declarations and per-message markup are counted as the model sees them.
    /// Images are expanded by the processor, which decodes and resizes them; count text-only entries when speed matters.
    public func promptTokenCount(for entries: [Transcript.Entry], tools: [Transcript.ToolDefinition]) async throws -> Int {
        var messages = try TranscriptConverter.mlxMessages(for: entries)
        if messages.isEmpty { messages = [Chat.Message.user("")] }
        let specs = try ToolCallingConversions.makeToolSpecs(from: tools)
        let container = try await loadContainer()
        return try await container.perform(nonSendable: messages) { context, messages in
            let input = try await context.processor.prepare(input: UserInput(chat: messages, tools: specs.isEmpty ? nil : specs))
            return input.text.tokens.dim(-1)
        }
    }
}

#endif  // canImport(FoundationModels)
#endif  // FoundationModelsIntegration
