import Foundation
import RChat
import RHome
import os

/// Runs a turn on the one model the person selected. When it fails, the turn fails with that model's own error: there is no other model to try,
/// and a turn that may already have run a tool is never replayed either, since that would repeat an outward action.
public struct RoutedChatModel: ChatModel {
    private let backend: DeferredBackend?
    private let refusal: ModelFailure?
    private let notices: [String]
    private let answered: (model: String, provider: String)?
    private let build: @Sendable (LocalBackend) -> any ChatModel
    private let adapt: @Sendable (Int, ModelRequest) -> ModelRequest
    private let started = OSAllocatedUnfairLock(initialState: [any ChatModel]())

    /// `refusal` is why the selected model cannot start, which every stream throws. `notices` are quiet lines shown above the reply, such as that the model can only chat.
    /// `adapt` reshapes the request for the context window of the selected model;
    /// `build` sees the same backend and sizes the tools to it.
    public static func make(router: ModelRouter, local: DeferredBackend, notices: [String] = [], adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest = { $1 },
                            build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> RoutedChatModel {
        var refusal = router.blocker(), backend: DeferredBackend?
        if refusal == nil {
            do { backend = router.selection == .apple ? local : DeferredBackend(try await router.backend(local: local)) }
            catch { refusal = (error as? ModelFailure) ?? ModelFailure.notReady(error.localizedDescription) }
        }
        return RoutedChatModel(backend: backend, refusal: refusal, notices: notices, answered: router.recorded, adapt: adapt, build: build)
    }

    private init(backend: DeferredBackend?, refusal: ModelFailure?, notices: [String], answered: (model: String, provider: String)?,
                 adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest, build: @escaping @Sendable (LocalBackend) -> any ChatModel) {
        self.backend = backend; self.refusal = refusal; self.notices = notices; self.answered = answered; self.adapt = adapt; self.build = build
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard let backend, refusal == nil else { return continuation.finish(throwing: ChatError.unavailable((refusal ?? .noModelSelected).noted().message)) }
                if let answered { continuation.yield(.answered(model: answered.model, provider: answered.provider)) }
                for notice in notices { continuation.yield(.notice(notice)) }
                let loaded = await backend()
                let model = build(loaded)
                started.withLock { $0.append(model) }
                do {
                    for try await event in model.stream(adapt(loaded.contextSize, request)) { continuation.yield(event) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { for model in started.withLock({ $0 }) { await model.finished() } }
}
