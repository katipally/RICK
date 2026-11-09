import Foundation
import FoundationModels
import RChat

/// Where the side jobs run, as Settings stores it: `same` as the chat, `local`, `pcc`, or a provider's model as `provider:model`. Anything else means `same`.
public enum HelperChoice: Sendable, Equatable {
    case same, local, pcc, cloud(CloudProvider, model: String)

    public init(setting: String) {
        switch setting {
        case "local": self = .local
        case "pcc": self = .pcc
        default:
            let parts = setting.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, let provider = CloudProvider(rawValue: parts[0]) { self = .cloud(provider, model: parts[1]) } else { self = .same }
        }
    }

    public var setting: String {
        switch self {
        case .same: "same"
        case .local: "local"
        case .pcc: "pcc"
        case .cloud(let provider, let model): "\(provider.rawValue):\(model)"
        }
    }

    /// Tools whose results hold Time Travel, meeting or screen text.
    public static let screenTextTools: Set<String> = ["timeline", "meeting_search", "brief", "screen_context", "computer"]

    /// The tool results a summary of the chat must leave out before this choice reads it. Only a helper that answers off this Mac somewhere the chat route does not (`chatOffMac`, by target name)
    /// is held back, and only while Time Travel cloud access is off: the chat route was never allowed to send those results anywhere else.
    public func summaryWithheld(chatOffMac: [String], timelineCloudAccess: Bool) -> Set<String> {
        let target: RouteTarget
        switch self {
        case .same, .local: return []
        case .pcc: target = .pcc
        case .cloud(let provider, _): target = .cloud(provider)
        }
        return timelineCloudAccess || chatOffMac.contains(target.name) ? [] : Self.screenTextTools
    }
}

extension ModelRouter {
    /// Where the desktop worker, its checker, the screen reader and the skill review run: the first target the route allows that is not this Mac,
    /// or nil when the route lands on the device. Skips and fallback order are the chat's, and a target that fails is marked down as a chat turn marks it, so the next call moves along.
    /// With "If unavailable, use This Mac" off and nothing usable, the backend refuses with the chat's reason instead of nil, so a sub-agent never runs on the device unasked.
    public func remoteBackend(_ need: Need, localWindow: Int, localSeesImages: Bool) async -> LocalBackend? {
        let plan = plan(need, localWindow: localWindow, localSeesImages: localSeesImages)
        for target in plan.targets {
            if target == .local { return nil }
            if let backend = await watched(target) { return backend }
        }
        guard !fallbackToLocal else { return nil }
        let reason = plan.refusal.isEmpty ? String(localized: "The chosen model could not start. \(Self.fallbackOffNote)", bundle: .module, comment: "Error shown when a sub-agent has nowhere allowed to run; the argument is a sentence") : plan.refusal
        return LocalBackend(model: RefusingModel(reason: reason), contextSize: Self.cloudContextTokens) { _, _ in 0 }
    }

    /// The backend a side job runs on when `choice` names somewhere it may go, or nil when the job follows the chat's route instead.
    /// A job that reads images only goes to a target that reads them, and `local` is only for text. Consent, keys, the network and earlier failures are the chat's: a target the chat would skip is not used.
    public func helperBackend(_ choice: HelperChoice, images: Bool, localWindow: Int, localSeesImages: Bool) async -> LocalBackend? {
        var router = self
        router.fallbackToLocal = false
        router.imageRoute = "same"
        let target: RouteTarget
        switch choice {
        case .same: return nil
        case .local: return images || !AppleSystemModel.status.isAvailable ? nil : .apple
        case .pcc:
            guard consent.privateCloud else { return nil }
            router.preference = .pcc
            target = .pcc
        case .cloud(let provider, let model):
            router.preference = .cloud(provider)
            target = .cloud(provider)
            router.models[provider.rawValue] = model
        }
        guard router.plan(Need(tokens: 0, images: images), localWindow: localWindow, localSeesImages: localSeesImages).targets == [target] else { return nil }
        return await router.watched(target)
    }

    /// Whether `choice` reads images, which the screen reader, the desktop worker and its checker need. `same` follows the chat, so it counts as reading.
    public func helperReadsImages(_ choice: HelperChoice) -> Bool {
        switch choice {
        case .same: return true
        case .local: return false
        case .pcc: return Self.pccEntitled && Self.pcc.capabilities.contains(.vision)
        case .cloud(let provider, let model):
            var router = self
            router.models[provider.rawValue] = model
            return router.seesImages(provider)
        }
    }

    private func watched(_ target: RouteTarget) async -> LocalBackend? {
        guard var backend = try? await remote(target, box: FailureBox()) else { return nil }
        backend.model = HealthWatch.watching(backend.model, target: target, health: health)
        backend.replyFloor = Self.cloudReplyTokens
        return backend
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
