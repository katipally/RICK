import Foundation
import FoundationModels
import RChat

extension ModelRouter {
    /// Where the desktop worker, its checker, the screen reader and the skill review run: the first target the route allows that is not this Mac,
    /// or nil when the route lands on the device. Skips and fallback order are the chat's, and a target that fails is marked down as a chat turn marks it, so the next call moves along.
    /// With "If unavailable, use This Mac" off and nothing usable, the backend refuses with the chat's reason instead of nil, so a sub-agent never runs on the device unasked.
    public func remoteBackend(_ need: Need, localWindow: Int, localSeesImages: Bool) async -> LocalBackend? {
        let plan = plan(need, localWindow: localWindow, localSeesImages: localSeesImages)
        for target in plan.targets {
            if target == .local { return nil }
            guard var backend = try? await remote(target, box: FailureBox()) else { continue }
            backend.model = HealthWatch.watching(backend.model, target: target, health: health)
            backend.replyFloor = Self.cloudReplyTokens
            return backend
        }
        guard !fallbackToLocal else { return nil }
        let reason = plan.refusal.isEmpty ? String(localized: "The chosen model could not start. \(Self.fallbackOffNote)", bundle: .module, comment: "Error shown when a sub-agent has nowhere allowed to run; the argument is a sentence") : plan.refusal
        return LocalBackend(model: RefusingModel(reason: reason), contextSize: Self.cloudContextTokens) { _, _ in 0 }
    }
}

/// Stands in for a sub-agent's model when the route has nowhere allowed to run it: every call fails with the reason.
struct RefusingModel: LanguageModel {
    var reason: String
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling, .vision]) }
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

/// Marks a target down when a call on it fails the way that makes a chat turn fall back, since nothing else sees these calls fail.
final class HealthWatch: Hashable, Sendable {
    let target: RouteTarget
    let health: RouteHealth
    init(target: RouteTarget, health: RouteHealth) { self.target = target; self.health = health }

    static func watching(_ model: some LanguageModel, target: RouteTarget, health: RouteHealth) -> any LanguageModel {
        WatchedModel(base: model, watch: HealthWatch(target: target, health: health))
    }

    func failed(_ error: Error) {
        let kind = ErrorClassifier.classify(error)
        if RouteHealth.fallsBack.contains(kind) { health.fail(target, after: kind) }
    }

    static func == (a: HealthWatch, b: HealthWatch) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

struct WatchedModel<Base: LanguageModel>: LanguageModel {
    struct Config: Hashable, Sendable { var base: Base.Executor.Configuration; var watch: HealthWatch }
    typealias Executor = WatchedExecutor<Base>
    var base: Base
    var watch: HealthWatch
    var capabilities: LanguageModelCapabilities { base.capabilities }
    var executorConfiguration: Config { Config(base: base.executorConfiguration, watch: watch) }
}

struct WatchedExecutor<Base: LanguageModel>: LanguageModelExecutor {
    typealias Configuration = WatchedModel<Base>.Config
    typealias Model = WatchedModel<Base>
    let inner: Base.Executor
    let watch: HealthWatch
    init(configuration: Configuration) throws { inner = try Base.Executor(configuration: configuration.base); watch = configuration.watch }

    func prewarm(model: Model, transcript: Transcript) { inner.prewarm(model: model.base, transcript: transcript) }

    func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        do { try await inner.respond(to: request, model: model.base, streamingInto: channel) }
        catch { watch.failed(error); throw error }
    }
}
