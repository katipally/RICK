import Foundation
import RChat
import RHome
import os

/// Runs a turn on the first target of a plan and, when that target fails before the turn has done anything outside the chat,
/// on the next, saying so. A turn that may already have run a tool, or took a steer, is never replayed: that would repeat an outward action.
public struct RoutedChatModel: ChatModel {
    struct Attempt: Sendable { var hop: Hop; var backend: DeferredBackend; var failures: FailureBox }

    private let attempts: [Attempt]
    private let notices: [String]
    private let refusal: String
    private let health: RouteHealth
    private let recorder: @Sendable (Hop) -> (model: String, provider: String)?
    private let build: @Sendable (LocalBackend) -> any ChatModel
    private let adapt: @Sendable (Int, Bool, ModelRequest) -> ModelRequest
    private let started = OSAllocatedUnfairLock(initialState: [any ChatModel]())
    private let answering = OSAllocatedUnfairLock<Hop?>(initialState: nil)

    /// The target whose model the turn is running on now, which is the one that answers once a fallback has happened.
    public var answeredBy: RouteTarget? { answering.withLock { $0 }?.target }

    /// What a message row records for that answer, or nil while nothing has started and for the on-device model, which the caller names itself.
    public var recordedAnswer: (model: String, provider: String)? { answering.withLock { $0 }.flatMap(recorder) }

    /// Backends the plan's targets could not provide (a cloud model that will not start) are left out and named in the first notice.
    /// `local` is activated only when a turn lands on it.
    /// `adapt` reshapes the request for the context window and model family (whether it gets `SystemPrompt.enforcesToolUse` text) of the attempt, so a fallback to a small window or another family is not sent the prompt written for the first;
    /// `build` sees the same backend and sizes the tools to it.
    public static func make(plan: ModelRouter.Plan, router: ModelRouter, local: DeferredBackend, adapt: @escaping @Sendable (Int, Bool, ModelRequest) -> ModelRequest = { $2 },
                            build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, backends: [RouteTarget: DeferredBackend]) {
        var attempts: [Attempt] = [], notices = plan.notice.isEmpty ? [] : [plan.notice]
        for hop in plan.hops {
            let box = FailureBox()
            do { attempts.append(Attempt(hop: hop, backend: hop.target == .local ? local : DeferredBackend(try await router.using(hop).remote(hop.target, box: box)), failures: box)) }
            catch { notices.append("\(hop.name.prefix(1).uppercased() + hop.name.dropFirst()) could not start: \(error.localizedDescription)") }
        }
        var refusal = plan.refusal
        if attempts.isEmpty && refusal.isEmpty { refusal = (notices + [ModelRouter.addLocalNote]).joined(separator: " ") }
        return (RoutedChatModel(attempts: attempts, notices: notices, refusal: refusal, health: router.health, recorder: { router.recorded($0) }, adapt: adapt, build: build), Dictionary(attempts.map { ($0.hop.target, $0.backend) }) { first, _ in first })
    }

    private init(attempts: [Attempt], notices: [String], refusal: String, health: RouteHealth, recorder: @escaping @Sendable (Hop) -> (model: String, provider: String)?, adapt: @escaping @Sendable (Int, Bool, ModelRequest) -> ModelRequest,
                     build: @escaping @Sendable (LocalBackend) -> any ChatModel) {
        self.attempts = attempts; self.notices = notices; self.refusal = refusal; self.health = health; self.recorder = recorder; self.adapt = adapt; self.build = build
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                if attempts.isEmpty { return continuation.finish(throwing: ChatError.unavailable(refusal)) }
                for notice in notices { continuation.yield(.notice(notice)) }
                for (position, attempt) in attempts.enumerated() {
                    answering.withLock { $0 = attempt.hop }
                    let backend = await attempt.backend()
                    let enforces = recorder(attempt.hop).map { SystemPrompt.enforcesToolUse(provider: $0.provider, model: $0.model) } ?? true
                    let model = build(backend), shaped = adapt(backend.contextSize, enforces, request)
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
                        health.fail(attempt.hop, after: kind, retryAfter: (real as? HTTPFailure)?.retryAfter)
                        continuation.yield(.unrecorded)
                        let failed = attempt.hop.name, reason = Self.reason(kind, real, hop: attempt.hop), next = attempts[position + 1].hop.name
                        continuation.yield(.notice(String(localized: "Model fallback: \(failed) unavailable (\(reason)), using \(next)", bundle: .module, comment: "Notice shown above a reply after a fallback; the arguments are a model name, a reason phrase, and the model that answered instead")))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { for model in started.withLock({ $0 }) { await model.finished() } }

    private static func reason(_ kind: ErrorClass, _ error: Error, hop: Hop) -> String {
        RickLog.error("\(hop.name) failed: \(error.localizedDescription)")
        return switch kind {
        case .fatal where hop.target == .pcc: String(localized: "Apple declined it, since Private Cloud Compute needs an entitlement that Apple grants on request", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        case .auth: String(localized: "its key was rejected", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        case .billing: String(localized: "it is out of credit", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        case .modelNotFound: String(localized: "that model was not found", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        case .rateLimited: String(localized: "it is limiting requests", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        case .retryable: String(localized: "it could not be reached", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        default: String(localized: "it returned an error", bundle: .module, comment: "Why a model was unavailable, in the parentheses of: Model fallback: X unavailable (<reason>), using Y")
        }
    }
}
