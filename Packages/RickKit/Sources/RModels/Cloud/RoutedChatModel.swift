import Foundation
import RChat
import RHome
import os

/// Runs a turn on the first target of a plan and, when that target fails before the turn has done anything outside the chat,
/// on the next, saying so. A turn that may already have run a tool, or took a steer, is never replayed: that would repeat an outward action.
public struct RoutedChatModel: ChatModel {
    struct Attempt: Sendable { var target: RouteTarget; var backend: DeferredBackend; var failures: FailureBox }

    private let attempts: [Attempt]
    private let notices: [String]
    private let refusal: String
    private let health: RouteHealth
    private let recorder: @Sendable (RouteTarget) -> (model: String, provider: String)?
    private let build: @Sendable (LocalBackend) -> any ChatModel
    private let adapt: @Sendable (Int, ModelRequest) -> ModelRequest
    private let started = OSAllocatedUnfairLock(initialState: [any ChatModel]())
    private let answering = OSAllocatedUnfairLock<RouteTarget?>(initialState: nil)

    /// The target whose model the turn is running on now, which is the one that answers once a fallback has happened.
    public var answeredBy: RouteTarget? { answering.withLock { $0 } }

    /// What a message row records for that answer, or nil while nothing has started and for the on-device model, which the caller names itself.
    public var recordedAnswer: (model: String, provider: String)? { answeredBy.flatMap(recorder) }

    /// Backends the plan's targets could not provide (a cloud model that will not start) are left out and named in the first notice.
    /// `local` is activated only when a turn lands on it.
    /// `adapt` reshapes the request for the context window of the backend an attempt lands on, so a fallback to a small window is not sent the prompt written for a large one;
    /// `build` sees the same backend and sizes the tools to it.
    public static func make(plan: ModelRouter.Plan, router: ModelRouter, local: DeferredBackend, adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest = { $1 },
                            build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, backends: [RouteTarget: DeferredBackend]) {
        var attempts: [Attempt] = [], notices = plan.notice.isEmpty ? [] : [plan.notice]
        for target in plan.targets {
            let box = FailureBox()
            do { attempts.append(Attempt(target: target, backend: target == .local ? local : DeferredBackend(try await router.remote(target, box: box)), failures: box)) }
            catch { notices.append("\(target.name.prefix(1).uppercased() + target.name.dropFirst()) could not start: \(error.localizedDescription)") }
        }
        var refusal = plan.refusal
        if attempts.isEmpty {
            if router.fallbackToLocal { attempts = [Attempt(target: .local, backend: local, failures: FailureBox())] }
            else if refusal.isEmpty { refusal = (notices + [ModelRouter.fallbackOffNote]).joined(separator: " ") }
        }
        return (RoutedChatModel(attempts: attempts, notices: notices, refusal: refusal, health: router.health, recorder: { router.recorded($0) }, adapt: adapt, build: build), Dictionary(attempts.map { ($0.target, $0.backend) }) { first, _ in first })
    }

    private init(attempts: [Attempt], notices: [String], refusal: String, health: RouteHealth, recorder: @escaping @Sendable (RouteTarget) -> (model: String, provider: String)?, adapt: @escaping @Sendable (Int, ModelRequest) -> ModelRequest,
                     build: @escaping @Sendable (LocalBackend) -> any ChatModel) {
        self.attempts = attempts; self.notices = notices; self.refusal = refusal; self.health = health; self.recorder = recorder; self.adapt = adapt; self.build = build
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                if attempts.isEmpty { return continuation.finish(throwing: ChatError.unavailable(refusal)) }
                for notice in notices { continuation.yield(.notice(notice)) }
                for (position, attempt) in attempts.enumerated() {
                    answering.withLock { $0 = attempt.target }
                    let backend = await attempt.backend()
                    let model = build(backend), shaped = adapt(backend.contextSize, request)
                    started.withLock { $0.append(model) }
                    var committed = false
                    do {
                        for try await event in model.stream(shaped) {
                            switch event { case .toolStep, .steered: committed = true; default: break }
                            continuation.yield(event)
                        }
                        return continuation.finish()
                    } catch {
                        let real = attempt.failures.take() ?? error
                        var kind = ErrorClassifier.classify(real)
                        if kind == .cancelled && !Task.isCancelled { kind = .retryable }
                        guard !committed, !attempt.failures.toolsMayHaveRun, position + 1 < attempts.count, RouteHealth.fallsBack.contains(kind) else { return continuation.finish(throwing: error) }
                        health.fail(attempt.target, after: kind)
                        let failed = attempt.target.name, reason = Self.reason(kind, real, target: attempt.target), next = attempts[position + 1].target.name
                        continuation.yield(.notice(String(localized: "\(failed.prefix(1).uppercased() + failed.dropFirst()) could not answer: \(reason) Answering with \(next) instead.", bundle: .module, comment: "Notice shown above a reply after a fallback; the arguments are a model name, a reason sentence, and the model that answered instead")))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { for model in started.withLock({ $0 }) { await model.finished() } }

    private static func reason(_ kind: ErrorClass, _ error: Error, target: RouteTarget) -> String {
        RickLog.error("\(target.name) failed: \(error.localizedDescription)")
        return switch kind {
        case .fatal where target == .pcc: String(localized: "Apple declined the request. Private Cloud Compute needs an entitlement that Apple grants on request.", bundle: .module, comment: "Why a model could not answer, ends the sentence: X could not answer: <reason> Answering with Y instead.")
        case .auth: String(localized: "its key was rejected.", bundle: .module, comment: "Why a model could not answer, ends the sentence: X could not answer: <reason> Answering with Y instead.")
        case .rateLimited: String(localized: "it is limiting requests.", bundle: .module, comment: "Why a model could not answer, ends the sentence: X could not answer: <reason> Answering with Y instead.")
        case .retryable: String(localized: "it could not be reached.", bundle: .module, comment: "Why a model could not answer, ends the sentence: X could not answer: <reason> Answering with Y instead.")
        default: String(localized: "it returned an error.", bundle: .module, comment: "Why a model could not answer, ends the sentence: X could not answer: <reason> Answering with Y instead.")
        }
    }
}
