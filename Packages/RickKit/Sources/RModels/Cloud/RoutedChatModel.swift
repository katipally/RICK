import Foundation
import RChat
import os

/// Runs a turn on the first target of a plan and, when that target fails before the turn has done anything outside the chat,
/// on the next, saying so. A turn that already ran a tool or took a steer is never replayed: that would repeat an outward action.
public struct RoutedChatModel: ChatModel {
    struct Attempt: Sendable { var target: RouteTarget; var backend: LocalBackend; var failures: FailureBox }

    private let attempts: [Attempt]
    private let notices: [String]
    private let health: RouteHealth
    private let build: @Sendable (LocalBackend) -> any ChatModel
    private let started = OSAllocatedUnfairLock(initialState: [any ChatModel]())

    /// Backends the plan's targets could not provide (a cloud model that will not start) are left out and named in the first notice.
    public static func make(plan: ModelRouter.Plan, router: ModelRouter, local: LocalBackend, build: @escaping @Sendable (LocalBackend) -> any ChatModel) async -> (model: RoutedChatModel, backends: [RouteTarget: LocalBackend]) {
        var attempts: [Attempt] = [], notices = plan.notice.isEmpty ? [] : [plan.notice]
        for target in plan.targets {
            let box = FailureBox()
            do { attempts.append(Attempt(target: target, backend: try await router.backend(target, local: local, box: box), failures: box)) }
            catch { notices.append("\(target.name.prefix(1).uppercased() + target.name.dropFirst()) could not start: \(error.localizedDescription)") }
        }
        if attempts.isEmpty { attempts = [Attempt(target: .local, backend: local, failures: FailureBox())] }
        return (RoutedChatModel(attempts: attempts, notices: notices, health: router.health, build: build), Dictionary(attempts.map { ($0.target, $0.backend) }) { first, _ in first })
    }

    private init(attempts: [Attempt], notices: [String], health: RouteHealth, build: @escaping @Sendable (LocalBackend) -> any ChatModel) {
        self.attempts = attempts; self.notices = notices; self.health = health; self.build = build
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                for notice in notices { continuation.yield(.notice(notice)) }
                for (position, attempt) in attempts.enumerated() {
                    let model = build(attempt.backend)
                    started.withLock { $0.append(model) }
                    var committed = false
                    do {
                        for try await event in model.stream(request) {
                            switch event { case .toolStep, .steered: committed = true; default: break }
                            continuation.yield(event)
                        }
                        return continuation.finish()
                    } catch {
                        let real = attempt.failures.take() ?? error
                        var kind = ErrorClassifier.classify(real)
                        if kind == .cancelled && !Task.isCancelled { kind = .retryable }
                        guard !committed, position + 1 < attempts.count, Self.fallsBack.contains(kind) else { return continuation.finish(throwing: error) }
                        health.fail(attempt.target, for: kind == .auth || kind == .fatal && attempt.target == .pcc ? RouteHealth.untilFixed : RouteHealth.cooldown)
                        continuation.yield(.notice("\(attempt.target.name.prefix(1).uppercased() + attempt.target.name.dropFirst()) could not answer: \(Self.reason(kind, real, target: attempt.target)) Answering with \(attempts[position + 1].target.name) instead."))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func finished() async { for model in started.withLock({ $0 }) { await model.finished() } }

    private static let fallsBack: Set<ErrorClass> = [.auth, .rateLimited, .retryable, .fatal]

    private static func reason(_ kind: ErrorClass, _ error: Error, target: RouteTarget) -> String {
        switch kind {
        case .fatal where target == .pcc: "Apple declined the request. Private Cloud Compute needs an entitlement that Apple grants on request."
        case .auth: "its key was rejected."
        case .rateLimited: "it is limiting requests."
        case .retryable: "it could not be reached."
        default: error.localizedDescription.hasSuffix(".") ? error.localizedDescription : error.localizedDescription + "."
        }
    }
}
