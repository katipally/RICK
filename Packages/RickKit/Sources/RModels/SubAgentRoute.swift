import Foundation
import FoundationModels
import RChat

/// The kinds of side job Settings places separately, as the keys of `aux_models`.
public enum AuxSlot: String, Sendable, CaseIterable {
    /// Summaries, skill review, and a crew's judge and combiner.
    case fast
    /// Reading screens and pictures.
    case vision
    /// Spoken turns, which want a quick first word.
    case voice
}

/// Where a slot runs, as Settings stores it: `same` as the chat, `local`, `pcc`, or a provider with an optional model as `provider[:model]`; a provider alone means its chosen model. Anything else means `same`.
public enum HelperChoice: Sendable, Equatable {
    case same, local, pcc, cloud(CloudProvider, model: String)

    public init(setting: String) {
        switch setting {
        case "local": self = .local
        case "pcc": self = .pcc
        default:
            let parts = setting.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if let provider = CloudProvider(rawValue: parts[0]) { self = .cloud(provider, model: parts.count == 2 ? parts[1] : "") } else { self = .same }
        }
    }

    public var setting: String {
        switch self {
        case .same: "same"
        case .local: "local"
        case .pcc: "pcc"
        case .cloud(let provider, let model): model.isEmpty ? provider.rawValue : "\(provider.rawValue):\(model)"
        }
    }

    /// The chain line that puts a turn here, or nil for `same`.
    public var entry: ChainEntry? {
        switch self {
        case .same: nil
        case .local: ChainEntry(route: .local)
        case .pcc: ChainEntry(route: .pcc)
        case .cloud(let provider, let model): ChainEntry(route: .cloud(provider), model: model.isEmpty ? nil : model)
        }
    }

    /// Tools whose results hold meeting or screen text.
    public static let screenTextTools: Set<String> = ["meeting_search", "meetings", "brief", "screen_context", "computer", "personal"]

    /// The tool results a summary of the chat must leave out before this choice reads it. Only a helper that answers off this Mac somewhere the chat route does not (`chatOffMac`, by target name)
    /// is held back: the chat route was never allowed to send those results anywhere else.
    public func summaryWithheld(chatOffMac: [String]) -> Set<String> {
        let target: RouteTarget
        switch self {
        case .same, .local: return []
        case .pcc: target = .pcc
        case .cloud(let provider, _): target = .cloud(provider)
        }
        return chatOffMac.contains(target.name) ? [] : Self.screenTextTools
    }
}

extension ModelRouter {
    /// Where the desktop worker, its checker, the screen reader and the skill review run: the first hop the chain allows that is not this Mac,
    /// or nil when the chain lands on the device. Skips and fallback order are the chat's, and a hop that fails is marked down as a chat turn marks it, so the next call moves along.
    /// With nothing usable and This Mac not in the chain, the backend refuses with the chat's reason instead of nil, so a sub-agent never runs on the device unasked.
    public func remoteBackend(_ need: Need, localWindow: Int, localSeesImages: Bool) async -> LocalBackend? {
        let plan = plan(need, localWindow: localWindow, localSeesImages: localSeesImages)
        for hop in plan.hops {
            if hop.target == .local { return nil }
            if let backend = await watched(hop) { return backend }
        }
        let reason = plan.refusal.isEmpty ? String(localized: "The chosen model could not start. \(Self.addLocalNote)", bundle: .module, comment: "Error shown when a sub-agent has nowhere allowed to run; the argument is a sentence") : plan.refusal
        return LocalBackend(model: RefusingModel(reason: reason), contextSize: Self.cloudContextTokens) { _, _ in 0 }
    }

    /// The backend a side job runs on when `choice` names somewhere it may go, or nil when the job follows the chat's route instead.
    /// A job that reads images only goes to a target that reads them, and `local` is only for text. Consent, keys, the network and earlier failures are the chat's: a target the chat would skip is not used.
    public func helperBackend(_ choice: HelperChoice, images: Bool, localWindow: Int, localSeesImages: Bool) async -> LocalBackend? {
        var router = self
        router.auxModels = [:]
        let hop: Hop
        switch choice {
        case .same: return nil
        case .local: return images || !AppleSystemModel.status.isAvailable ? nil : .apple
        case .pcc:
            guard consent.privateCloud else { return nil }
            hop = Hop(.pcc)
        case .cloud(let provider, let model): hop = Hop(.cloud(provider), model: model.isEmpty ? nil : model)
        }
        router.chain = choice.entry.map { [$0] } ?? []
        guard router.plan(Need(tokens: 0, images: images), localWindow: localWindow, localSeesImages: localSeesImages).hops == [hop] else { return nil }
        return await router.watched(hop)
    }

    /// Whether `choice` reads images, which the screen reader, the desktop worker and its checker need. `same` follows the chat, so it counts as reading.
    public func helperReadsImages(_ choice: HelperChoice) -> Bool {
        switch choice {
        case .same: return true
        case .local: return false
        case .pcc: return Self.pccEntitled && Self.pcc.capabilities.contains(.vision)
        case .cloud(let provider, let model):
            return using(Hop(.cloud(provider), model: model.isEmpty ? nil : model)).seesImages(provider)
        }
    }

    private func watched(_ hop: Hop) async -> LocalBackend? {
        guard var backend = try? await using(hop).remote(hop.target, box: FailureBox()) else { return nil }
        backend.model = HealthWatch.watching(backend.model, hop: hop, health: health)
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

/// Marks a hop down when a call on it fails the way that makes a chat turn fall back, since nothing else sees these calls fail.
final class HealthWatch: Hashable, Sendable {
    let hop: Hop
    let health: RouteHealth
    init(hop: Hop, health: RouteHealth) { self.hop = hop; self.health = health }

    static func watching(_ model: some LanguageModel, hop: Hop, health: RouteHealth) -> any LanguageModel {
        WatchedModel(base: model, watch: HealthWatch(hop: hop, health: health))
    }

    func failed(_ error: Error) {
        let kind = ErrorClassifier.classify(error)
        if RouteHealth.fallsBack.contains(kind) { health.fail(hop, after: kind, retryAfter: (error as? HTTPFailure)?.retryAfter) }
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
