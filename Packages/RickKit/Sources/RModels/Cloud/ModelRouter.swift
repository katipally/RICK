import Foundation
import FoundationModels
import Network
import RChat
import RHome
import os

public enum RouteTarget: Hashable, Sendable {
    case local, pcc, cloud(CloudProvider)
    public var name: String {
        switch self {
        case .local: "the on-device model"
        case .pcc: "Apple Private Cloud Compute"
        case .cloud(let provider): "\(provider.company)’s model"
        }
    }
    public var sendsToThirdParty: Bool { if case .cloud = self { true } else { false } }
}

/// What the user chose in Settings. Anything unknown means `local`, so a bad value never sends data anywhere.
public enum RoutePreference: Sendable, Equatable {
    case local, auto, pcc, cloud(CloudProvider)
    public init(setting: String) {
        switch setting {
        case "auto": self = .auto
        case "pcc": self = .pcc
        default: self = CloudProvider(rawValue: setting).map(Self.cloud) ?? .local
        }
    }
    public var setting: String {
        switch self {
        case .local: "local"
        case .auto: "auto"
        case .pcc: "pcc"
        case .cloud(let provider): provider.rawValue
        }
    }
}

/// Providers the user agreed to send data to, and whether Private Cloud Compute may answer without being chosen by name. The Keychain-reading closure and the router both ask it, so withdrawing applies to the next request.
public final class ConsentLedger: Sendable {
    /// How the Private Cloud choice is stored beside the provider names, and what a message row records as its provider.
    public static let privateCloudKey = "apple-pcc"
    private let state: OSAllocatedUnfairLock<Set<CloudProvider>>
    private let privateCloudState: OSAllocatedUnfairLock<Bool>
    public init(_ granted: Set<CloudProvider> = [], privateCloud: Bool = false) { state = .init(initialState: granted); privateCloudState = .init(initialState: privateCloud) }
    public func granted(_ provider: CloudProvider) -> Bool { state.withLock { $0.contains(provider) } }
    public var privateCloud: Bool { privateCloudState.withLock { $0 } }
    public func replace(with names: [String]) {
        state.withLock { $0 = Set(names.compactMap(CloudProvider.init(rawValue:))) }
        privateCloudState.withLock { $0 = names.contains(Self.privateCloudKey) }
    }
}

/// Targets that failed, and until when. A key the provider rejected stays down until the key changes; a limit or an outage, for a while.
public final class RouteHealth: Sendable {
    public static let cooldown = Duration.seconds(300)
    public static let untilFixed = Duration.seconds(31_536_000)
    private let down = OSAllocatedUnfairLock(initialState: [RouteTarget: ContinuousClock.Instant]())
    public init() {}
    public func fail(_ target: RouteTarget, for duration: Duration) { down.withLock { $0[target] = .now + duration } }
    public func reset(_ target: RouteTarget) { down.withLock { _ = $0.removeValue(forKey: target) } }
    public func isDown(_ target: RouteTarget) -> Bool { down.withLock { $0[target].map { $0 > .now } ?? false } }
}

final class Reachability: Sendable {
    static let shared = Reachability()
    private let online = OSAllocatedUnfairLock(initialState: true)
    private init() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [online] path in online.withLock { $0 = path.status == .satisfied } }
        monitor.start(queue: .global(qos: .utility))
    }
    var isOnline: Bool { online.withLock { $0 } }
}

/// Picks where a reply is generated. Local always stays last, so Rick keeps working offline, without keys, and with a bad key.
public struct ModelRouter: Sendable {
    /// A working budget below every provider's window, so a long task is compacted before it turns slow and costly. Not a provider limit.
    public static let cloudContextTokens = 200_000
    public static let cloudReplyTokens = 16_000
    public static let cloudModelStall = Duration.seconds(300)

    public var preference: RoutePreference
    public var consent: ConsentLedger
    public var health: RouteHealth
    public var hasKey: @Sendable (CloudProvider) -> Bool
    public var pccReady: @Sendable () -> Bool = { PrivateCloudComputeLanguageModel().isAvailable }
    public var online: @Sendable () -> Bool = { Reachability.shared.isOnline }
    public var models: [String: String] = [:]
    public var keychain = CloudProvider.keychain
    public var session = URLSession.shared

    public init(preference: RoutePreference, consent: ConsentLedger, health: RouteHealth, models: [String: String] = [:], keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared, hasKey: (@Sendable (CloudProvider) -> Bool)? = nil) {
        self.preference = preference; self.consent = consent; self.health = health; self.models = models; self.keychain = keychain; self.session = session
        self.hasKey = hasKey ?? { (try? keychain.read($0.rawValue)) != nil }
    }

    /// What Settings tells the user about Apple's cloud model, including why it can still be refused.
    public static var pccNote: String {
        switch PrivateCloudComputeLanguageModel().availability {
        case .available: "Apple reports Private Cloud Compute as available. It needs an entitlement that Apple grants on request, so a build without it is refused when a reply is sent. Rick then answers on this Mac and says so."
        case .unavailable(.deviceNotEligible): "This Mac does not support Apple Intelligence, so Private Cloud Compute is off."
        case .unavailable(.systemNotReady): "Private Cloud Compute is not ready yet. Check Apple Intelligence in System Settings."
        case .unavailable: "Private Cloud Compute is unavailable."
        }
    }

    public struct Need: Sendable {
        public var tokens: Int, images: Bool
        public init(tokens: Int, images: Bool) { self.tokens = tokens; self.images = images }
        public init(_ request: ModelRequest) {
            let words = request.system.utf8.count + request.turnContext.utf8.count + request.messages.reduce(0) { $0 + $1.plainText.utf8.count }
            let pictures = request.messages.reduce(0) { total, message in total + message.content.filter { if case .image = $0 { true } else { false } }.count }
            self.init(tokens: Int(Double(words) / 3.5) + pictures * Int(Wire.imageTokens), images: pictures > 0)
        }
    }

    public struct Plan: Equatable, Sendable {
        public var targets: [RouteTarget]
        /// A plain account of every target skipped before the first usable one, or empty when the first choice is used.
        public var notice: String
    }

    /// The context window a target answers with. `local` stands in when Private Cloud Compute does not report one.
    public static func window(of target: RouteTarget, local: Int) async -> Int {
        switch target {
        case .local: local
        case .pcc: (try? await PrivateCloudComputeLanguageModel().contextSize) ?? local
        case .cloud: cloudContextTokens
        }
    }

    /// Auto uses a cloud model only when the request would crowd the on-device window or carries images that model cannot read.
    /// Private Cloud Compute answers only when it is chosen by name or the user turned Private Cloud on, so an unconsented request stays on this Mac.
    public func plan(_ need: Need, localWindow: Int, localSeesImages: Bool) -> Plan {
        let providers = CloudProvider.allCases.map(RouteTarget.cloud)
        let chain: [RouteTarget] = switch preference {
        case .local: [.local]
        case .pcc: [.pcc, .local]
        case .cloud(let provider): [.cloud(provider), .pcc, .local]
        case .auto: need.tokens > localWindow / 2 || need.images && !localSeesImages ? (consent.privateCloud ? [.pcc] : []) + providers + [.local] : [.local]
        }
        var skipped: [String] = [], targets: [RouteTarget] = []
        for target in chain {
            if let reason = unusable(target) { if targets.isEmpty { skipped.append("\(target.name) (\(reason))") } }
            else { targets.append(target) }
        }
        let notice = skipped.isEmpty ? "" : "Not using \(skipped.joined(separator: ", ")). Answering with \(targets.first?.name ?? "nothing") instead."
        return Plan(targets: targets, notice: notice)
    }

    private func unusable(_ target: RouteTarget) -> String? {
        switch target {
        case .local: nil
        case .pcc:
            !online() ? "offline" : health.isDown(target) ? "it failed earlier" : !pccReady() ? "not available on this Mac" : preference == .pcc || consent.privateCloud ? nil : "waiting for your OK"
        case .cloud(let provider):
            !online() ? "offline" : !hasKey(provider) ? "no API key" : !consent.granted(provider) ? "waiting for your OK" : health.isDown(target) ? "it was rejecting or limiting requests" : nil
        }
    }

    /// The backend a target answers with. `box` collects what its provider throws, so a failure keeps its real class.
    func backend(_ target: RouteTarget, local: LocalBackend, box: FailureBox) async throws -> LocalBackend {
        target == .local ? local : try await remote(target, box: box)
    }

    /// The backend of a target that is not on this Mac. `.local` is not one, and the caller activates it only when a turn lands there.
    func remote(_ target: RouteTarget, box: FailureBox) async throws -> LocalBackend {
        switch target {
        case .local: throw ChatError.invalidRequest("The on-device model answers through the caller's own backend.")
        case .pcc:
            let model = PrivateCloudComputeLanguageModel()
            return Self.overNetwork(LocalBackend(model: Self.recording(model, box), contextSize: try await model.contextSize, generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
        case .cloud(let provider):
            let transport = CloudTransport(session: session) { [consent, keychain] in
                guard consent.granted(provider) else { throw CloudBlock.noConsent(provider) }
                guard let key = try keychain.read(provider.rawValue), !key.isEmpty else { throw CloudBlock.noKey(provider) }
                return key
            }
            let id = modelID(provider)
            let model: any LanguageModel = switch provider {
            case .anthropic: Self.recording(AnthropicModel(transport: transport, modelID: id), box)
            case .google: Self.recording(GoogleModel(transport: transport, modelID: id), box)
            }
            return Self.overNetwork(LocalBackend(model: model, contextSize: Self.cloudContextTokens, generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
        }
    }

    func modelID(_ provider: CloudProvider) -> String { models[provider.rawValue] ?? provider.defaultModel }

    /// What a message row records for a reply a remote target wrote, or nil for the on-device model, which the caller knows by its own name.
    public func recorded(_ target: RouteTarget) -> (model: String, provider: String)? {
        switch target {
        case .local: nil
        case .pcc: ("apple.private-cloud-compute", ConsentLedger.privateCloudKey)
        case .cloud(let provider): (modelID(provider), provider.rawValue)
        }
    }

    private static func overNetwork(_ backend: LocalBackend) -> LocalBackend {
        var backend = backend
        backend.modelStall = cloudModelStall
        return backend
    }

    private static func recording(_ model: some LanguageModel, _ box: FailureBox) -> any LanguageModel { RecordedModel(base: model, box: box) }
}

/// The error a provider actually threw. The chat layer rewrites errors into sentences, and the router needs the class they had.
final class FailureBox: Hashable, Sendable {
    private let error = OSAllocatedUnfairLock<Error?>(initialState: nil)
    private let toolRound = OSAllocatedUnfairLock(initialState: false)
    func record(_ failure: Error?) { error.withLock { $0 = failure } }
    /// A round that finished while tools were on offer may have called one, and a tool that ran cannot be proven not to have, so the turn is not replayed.
    func finishedRound(offeringTools: Bool) { if offeringTools { toolRound.withLock { $0 = true } } }
    var toolsMayHaveRun: Bool { toolRound.withLock { $0 } }
    func take() -> Error? { error.withLock { defer { $0 = nil }; return $0 } }
    static func == (a: FailureBox, b: FailureBox) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

struct RecordedModel<Base: LanguageModel>: LanguageModel {
    struct Config: Hashable, Sendable { var base: Base.Executor.Configuration; var box: FailureBox }
    typealias Executor = RecordedExecutor<Base>
    var base: Base
    var box: FailureBox
    var capabilities: LanguageModelCapabilities { base.capabilities }
    var executorConfiguration: Config { Config(base: base.executorConfiguration, box: box) }
}

struct RecordedExecutor<Base: LanguageModel>: LanguageModelExecutor {
    typealias Configuration = RecordedModel<Base>.Config
    typealias Model = RecordedModel<Base>
    let inner: Base.Executor
    let box: FailureBox
    init(configuration: Configuration) throws { inner = try Base.Executor(configuration: configuration.base); box = configuration.box }

    func prewarm(model: Model, transcript: Transcript) { inner.prewarm(model: model.base, transcript: transcript) }

    func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        do { try await inner.respond(to: request, model: model.base, streamingInto: channel); box.record(nil); box.finishedRound(offeringTools: !request.enabledToolDefinitions.isEmpty) }
        catch { box.record(error); throw error }
    }
}
