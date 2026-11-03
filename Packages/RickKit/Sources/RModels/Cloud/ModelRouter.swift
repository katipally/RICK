import Foundation
import FoundationModels
import Network
import RChat
import RHome
import Security
import os

public enum RouteTarget: Hashable, Sendable {
    case local, pcc, apple, cloud(CloudProvider)
    public var name: String {
        switch self {
        case .local: "the on-device model"
        case .apple: "Apple Intelligence"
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
    /// The failures that move a turn to the next target.
    static let fallsBack: Set<ErrorClass> = [.auth, .rateLimited, .retryable, .fatal]
    /// Marks `target` down for as long as a failure of this class lasts: until the key changes for a rejected one, a cooldown otherwise.
    func fail(_ target: RouteTarget, after kind: ErrorClass) { fail(target, for: kind == .auth || kind == .fatal && target == .pcc ? Self.untilFixed : Self.cooldown) }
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
    public var pccReady: @Sendable () -> Bool = { Self.pccEntitled && Self.pcc.isAvailable }
    public var appleSeesImages: @Sendable () -> Bool = { AppleSystemModel.status.isAvailable && AppleSystemModel.supportsImages }
    public var online: @Sendable () -> Bool = { Reachability.shared.isOnline }
    public var models: [String: String] = [:]
    /// Whether a failed or unusable choice is answered on this Mac. Off ends the chain at the chosen target.
    public var fallbackToLocal = true
    /// Thinking level per provider rawValue, as Settings stores it.
    public var efforts: [String: String] = [:]
    /// `same`, `apple`, or a provider's name: where a request with images is read.
    public var imageRoute = "same"
    /// Server address per provider; only `custom` reads it.
    public var baseURLs: [String: String] = [:]
    public var catalog = CloudModelList.shared
    var learned = LearnedQuirks.shared
    public var keychain = CloudProvider.keychain
    public var session = URLSession.shared

    public init(preference: RoutePreference, consent: ConsentLedger, health: RouteHealth, models: [String: String] = [:], baseURLs: [String: String] = [:], keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared, hasKey: (@Sendable (CloudProvider) -> Bool)? = nil) {
        self.preference = preference; self.consent = consent; self.health = health; self.models = models; self.baseURLs = baseURLs; self.keychain = keychain; self.session = session
        self.hasKey = hasKey ?? { (try? keychain.read($0.rawValue)) != nil }
    }

    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "perf")

    /// Whether this build carries Apple's Private Cloud Compute entitlement. Without it every model created here prewarms a session that Apple refuses, so nothing may touch `pcc` until this says yes.
    static let pccEntitled = SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.developer.private-cloud-compute" as CFString, nil) } as? Bool == true
    /// One model for the process, because each one creates sessions of its own.
    static let pcc = PrivateCloudComputeLanguageModel()

    /// What Settings tells the user about Apple's cloud model, including why it can still be refused. Read once, since Settings asks on every render.
    public static let pccNote: String = {
        guard pccEntitled else { return "Private Cloud Compute is unavailable because this build of Rick does not have Apple's Private Cloud Compute entitlement, which Apple grants on request. Rick answers on this Mac." }
        return switch pcc.availability {
        case .available: "Apple reports Private Cloud Compute as available. It needs an entitlement that Apple grants on request, so a build without it is refused when a reply is sent. Rick then answers on this Mac and says so."
        case .unavailable(.deviceNotEligible): "This Mac does not support Apple Intelligence, so Private Cloud Compute is off."
        case .unavailable(.systemNotReady): "Private Cloud Compute is not ready yet. Check Apple Intelligence in System Settings."
        case .unavailable: "Private Cloud Compute is unavailable."
        }
    }()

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
        /// Why a turn cannot run, or empty. Set when "If unavailable, use This Mac" is off and the chosen target is unusable: nothing else answers.
        public var refusal = ""
    }

    static let fallbackOffNote = "\"If unavailable, use This Mac\" is off, so Rick did not switch."

    /// The context window a target answers with. `local` stands in when Private Cloud Compute does not report one.
    public func window(of target: RouteTarget, local: Int) async -> Int {
        switch target {
        case .local: local
        case .apple: LocalBackend.apple.contextSize
        case .pcc: Self.pccEntitled ? (try? await Self.pcc.contextSize) ?? local : local
        case .cloud(let provider): await contextTokens(provider)
        }
    }

    /// Auto uses a cloud model only when the request would crowd the on-device window or carries images that model cannot read.
    /// Private Cloud Compute answers only when it is chosen by name or the user turned Private Cloud on, so an unconsented request stays on this Mac.
    public func plan(_ need: Need, localWindow: Int, localSeesImages: Bool) -> Plan {
        let interval = Self.signposter.beginInterval("plan")
        defer { Self.signposter.endInterval("plan", interval) }
        let providers = CloudProvider.allCases.map(RouteTarget.cloud)
        let fallback: [RouteTarget] = fallbackToLocal ? [.local] : []
        var chain: [RouteTarget] = switch preference {
        case .local: [.local]
        case .pcc: [.pcc] + fallback
        case .cloud(let provider): [.cloud(provider)] + fallback
        case .auto: need.tokens > localWindow / 2 || need.images && !localSeesImages ? (consent.privateCloud ? [.pcc] : []) + providers + [.local] : [.local]
        }
        if need.images { chain = readingImages(chain, localSeesImages: localSeesImages) }
        var skipped: [String] = [], targets: [RouteTarget] = []
        for target in chain {
            if let reason = unusable(target) { if targets.isEmpty { skipped.append("\(target.name) (\(reason))") } }
            else { targets.append(target) }
        }
        if targets.isEmpty && !skipped.isEmpty {
            // This Mac can answer unless a picture it cannot read is in the way, so the toggle is blamed only when it is what removed this Mac from the chain.
            let cause = !fallbackToLocal && (!need.images || localSeesImages) ? Self.fallbackOffNote : "Nothing available can read the attached picture, because the model on this Mac cannot see images."
            return Plan(targets: [], notice: "", refusal: "Not using \(skipped.joined(separator: ", ")). \(cause)")
        }
        let notice = skipped.isEmpty ? "" : "Not using \(skipped.joined(separator: ", ")). Answering with \(targets.first?.name ?? RouteTarget.local.name) instead."
        return Plan(targets: targets, notice: notice)
    }

    /// A request with images goes where `imageRoute` says. `same` keeps the chat's targets that can read them and puts Apple Intelligence in place of those that cannot.
    private func readingImages(_ chain: [RouteTarget], localSeesImages: Bool) -> [RouteTarget] {
        let explicit: RouteTarget? = imageRoute == "apple" ? .apple : CloudProvider(rawValue: imageRoute).map(RouteTarget.cloud)
        if let explicit {
            let fallback: RouteTarget = localSeesImages ? .local : .apple
            let reader = reads(explicit, localSeesImages: localSeesImages) ? explicit : .apple
            return [reader] + (fallbackToLocal && reader != fallback ? [fallback] : [])
        }
        let kept = chain.filter { reads($0, localSeesImages: localSeesImages) }
        return kept.count < chain.count ? kept + [.apple] : kept
    }

    private func reads(_ target: RouteTarget, localSeesImages: Bool) -> Bool {
        switch target {
        case .local: localSeesImages
        case .apple: true
        case .pcc: Self.pccEntitled && Self.pcc.capabilities.contains(.vision)
        case .cloud(let provider): seesImages(provider)
        }
    }

    /// Whether the chosen model of a provider reads images. A server that does not say is taken not to, so a picture is not sent to a model that would refuse it.
    public func seesImages(_ provider: CloudProvider) -> Bool {
        switch provider {
        case .anthropic, .google, .openai: true
        case .minimax: modelID(provider).hasPrefix("MiniMax-M3")
        case .openrouter, .custom: baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.acceptsImages == true
        }
    }

    /// The level Settings holds for a provider, or `default` when none is set or the chosen model has no such level.
    func effort(_ provider: CloudProvider) -> Effort {
        guard let level = efforts[provider.rawValue].flatMap(Effort.init(rawValue:)), Effort.levels(provider: provider.rawValue, modelID: modelID(provider)).contains(level) else { return .default }
        return level
    }

    private func unusable(_ target: RouteTarget) -> String? {
        switch target {
        case .local: nil
        case .apple: appleSeesImages() ? nil : "it cannot read images here"
        case .pcc:
            !online() ? "offline" : health.isDown(target) ? "it failed earlier" : !pccReady() ? "not available on this Mac" : preference == .pcc || consent.privateCloud ? nil : "waiting for your OK"
        case .cloud(let provider):
            !online() ? "offline" : provider.keyRequired && !hasKey(provider) ? "no API key" : baseURL(provider) == nil ? "no server address" : modelID(provider).isEmpty ? "no model chosen" : !consent.granted(provider) ? "waiting for your OK" : health.isDown(target) ? "it was rejecting or limiting requests" : nil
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
        case .apple: return LocalBackend.apple
        case .pcc:
            let model = Self.pcc
            return Self.overNetwork(LocalBackend(model: Self.recording(model, box), contextSize: try await model.contextSize, generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
        case .cloud(let provider):
            guard let base = baseURL(provider) else { throw CloudBlock.noAddress(provider) }
            let id = modelID(provider), transport = transport(provider)
            guard !id.isEmpty else { throw CloudBlock.noModel(provider) }
            let model: any LanguageModel = switch provider {
            case .anthropic, .minimax: Self.recording(AnthropicModel(transport: transport, modelID: id, baseURL: base, dialect: provider == .minimax ? .minimax : .anthropic, effort: effort(provider)), box)
            case .google: Self.recording(GoogleModel(transport: transport, modelID: id, effort: effort(provider)), box)
            case .openai: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: .openAI, learned: learned, effort: effort(provider)), box)
            case .openrouter: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: OpenAIQuirks(effortObject: true), learned: learned, effort: effort(provider), vision: seesImages(provider)), box)
            case .custom: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: OpenAIQuirks(echoesReasoning: base.host()?.localizedCaseInsensitiveContains("deepseek") == true), learned: learned, effort: effort(provider), vision: seesImages(provider)), box)
            }
            var backend = Self.overNetwork(LocalBackend(model: model, contextSize: await contextTokens(provider), generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
            backend.replyCeiling = backend.contextSize / 4
            return backend
        }
    }

    /// Consent and the key are checked each time the transport is used, so a withdrawn consent or a replaced key applies at once. A provider that needs no key sends none.
    private func transport(_ provider: CloudProvider) -> CloudTransport {
        CloudTransport(session: session) { [consent, keychain] in
            guard consent.granted(provider) else { throw CloudBlock.noConsent(provider) }
            if let key = try keychain.read(provider.rawValue), !key.isEmpty { return key }
            guard !provider.keyRequired else { throw CloudBlock.noKey(provider) }
            return ""
        }
    }

    func baseURL(_ provider: CloudProvider) -> URL? { provider.baseURL(entered: baseURLs[provider.rawValue]) }

    /// What the provider lists for the chosen model, else the provider's default. Capped at the working budget. The first call for a provider
    /// reads the list, which `listedModels` skips without consent or while offline and remembers once it has it.
    func contextTokens(_ provider: CloudProvider) async -> Int {
        _ = await listedModels(provider)
        let listed = baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.contextTokens
        return min(listed ?? provider.defaultContextTokens, Self.cloudContextTokens)
    }

    /// The models a provider serves, read from the provider when Rick is online and the person has agreed to send it data, else its built-in names.
    /// The read is remembered per provider and address; `refresh` asks again. A server with no address lists nothing.
    public func listedModels(_ provider: CloudProvider, refresh: Bool = false) async -> [ListedModel] {
        guard online(), consent.granted(provider), let base = baseURL(provider) else { return provider.models.map { ListedModel(id: $0) } }
        return await catalog.models(of: provider, at: base, transport: transport(provider), refresh: refresh)
    }

    func modelID(_ provider: CloudProvider) -> String { models[provider.rawValue] ?? provider.defaultModel }

    /// What a message row records for a reply a remote target wrote, or nil for the on-device model, which the caller knows by its own name.
    public func recorded(_ target: RouteTarget) -> (model: String, provider: String)? {
        switch target {
        case .local: nil
        case .apple: (AppleSystemModel.identifier, "apple-local")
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
