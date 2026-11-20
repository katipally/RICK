import Foundation
import FoundationModels
import RChat

extension ModelRouter {
    /// The selected model as a backend for work beside the chat: the desktop worker, its checker, the screen reader, side jobs and the skill review. Throws why it cannot start.
    private func ready(local: DeferredBackend) async throws -> LocalBackend {
        if let failure = blocker() { throw failure }
        var backend = try await self.backend(local: local)
        if selection != .apple { backend.replyFloor = Self.cloudReplyTokens }
        return backend
    }

    /// The backend of a side job (spotting, memory suggestions, dictation cleanup, meeting summaries), or nil when no model is selected or it cannot start: the job is then off, never moved to another model.
    public func sideBackend(local: DeferredBackend) async -> LocalBackend? { try? await ready(local: local) }

    /// The backend of a sub-agent a person waits on. A model that cannot start answers every call with the reason, so the failure reads like the chat's.
    public func workerBackend(local: DeferredBackend) async -> LocalBackend {
        do { return try await ready(local: local) }
        catch {
            let vision = await capabilities(local: Self.cloudContextTokens, localSeesImages: AppleSystemModel.status.isAvailable && AppleSystemModel.supportsImages)?.vision ?? false
            return LocalBackend(model: RefusingModel(reason: error.localizedDescription, vision: vision), contextSize: Self.cloudContextTokens) { _, _ in 0 }
        }
    }
}

/// Stands in for a sub-agent's model when the selected model cannot start: every call fails with the reason.
struct RefusingModel: LanguageModel {
    var reason: String
    var vision: Bool
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities(vision ? [.toolCalling, .vision] : [.toolCalling]) }
    var executorConfiguration: String { reason }

    struct Executor: LanguageModelExecutor {
        typealias Configuration = String
        typealias Model = RefusingModel
        let reason: String
        init(configuration: String) throws { reason = configuration }
        func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            throw ChatError.unavailable(reason)
        }
    }
}
