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
        case .local: String(localized: "the on-device model", bundle: .module, comment: "Names a model in a sentence about where a reply ran")
        case .apple: "Apple Intelligence"
        case .pcc: "Apple Private Cloud Compute"
        case .cloud(let provider): String(localized: "\(provider.company)’s model", bundle: .module, comment: "Names a model in a sentence about where a reply ran")
        }
    }

    /// Whether a prompt sent to this target is processed off this Mac. `.apple` is `SystemLanguageModel.default`, the on-device model, like `.local`.
    public var leavesMac: Bool {
        switch self {
        case .local, .apple: false
        case .pcc, .cloud: true
        }
    }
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
    private struct State {
        var online = true
        var watchers: [UUID: AsyncStream<Bool>.Continuation] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private init() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [state] path in
            let online = path.status == .satisfied
            let watchers = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
                guard state.online != online else { return [] }
                state.online = online
                return Array(state.watchers.values)
            }
            for watcher in watchers { watcher.yield(online) }
        }
        monitor.start(queue: .global(qos: .utility))
    }
    var isOnline: Bool { state.withLock { $0.online } }

    /// The current state, then each change. Ends when the caller stops listening.
    func changes() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let id = UUID()
            state.withLock { state in
                state.watchers[id] = continuation
                continuation.yield(state.online)
            }
            continuation.onTermination = { [state] _ in state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
        }
    }

    /// One value each time `changes` goes from offline to online, once it has stayed online for `settle`, so a connection that flaps prompts one reaction.
    /// A first value of online is not a return. O(changes).
    static func returns<Changes: AsyncSequence & Sendable>(_ changes: Changes, settle: Duration) -> AsyncStream<Void> where Changes.Element == Bool, Changes.Failure == Never {
        AsyncStream { continuation in
            let watch = Task {
                var before: Bool?
                var pending: Task<Void, Never>?
                for await online in changes {
                    defer { before = online }
                    if !online { pending?.cancel(); pending = nil }
                    guard online, before == false else { continue }
                    pending?.cancel()
                    pending = Task {
                        try? await Task.sleep(for: settle)
                        if !Task.isCancelled { continuation.yield() }
                    }
                }
                await pending?.value
                continuation.finish()
            }
            continuation.onTermination = { _ in watch.cancel() }
        }
    }
}

/// Picks where a reply is generated. Local always stays last, so Rick keeps working offline, without keys, and with a bad key.
public struct ModelRouter: Sendable {
    /// A working budget below every provider's window, so a long task is compacted before it turns slow and costly. Not a provider limit.
    public static let cloudContextTokens = 200_000
    /// The reply length asked of a cloud model when the request names none.
    public static let cloudReplyTokens = 16_000
    /// How long a request may stay silent, a keep-alive line included, before the turn gives up on it. Every line of the stream renews it, so a long reply that keeps flowing is never cut off.
    /// This is the limit for a wire that sends nothing before its first chunk, where reasoning or a long prefill can stay quiet for minutes.
    public static let cloudModelStall = Duration.seconds(300)
    /// For Anthropic and OpenRouter, which send a ping or keep-alive at once and throughout, so 90 seconds of silence means a dead connection, not thought. The same 90 as `TurnBudget.modelStall`.
    public static let cloudKeepAliveStall = Duration.seconds(90)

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

    /// Yields each time the network comes back after being down and has stayed up for `settle`. Starts with the network as it is now.
    public static func networkReturns(settle: Duration = .seconds(3)) -> AsyncStream<Void> { Reachability.returns(Reachability.shared.changes(), settle: settle) }

    /// Whether this build carries Apple's Private Cloud Compute entitlement. Without it every model created here prewarms a session that Apple refuses, so nothing may touch `pcc` until this says yes.
    static let pccEntitled = SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.developer.private-cloud-compute" as CFString, nil) } as? Bool == true
    /// One model for the process, because each one creates sessions of its own.
    static let pcc = PrivateCloudComputeLanguageModel()

    /// What Settings tells the user about Apple's cloud model, including why it can still be refused. Read once, since Settings asks on every render.
    public static let pccNote: String = {
        guard pccEntitled else { return String(localized: "Private Cloud Compute is unavailable because this build of Rick does not have Apple's Private Cloud Compute entitlement, which Apple grants on request. Rick answers on this Mac.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute") }
        return switch pcc.availability {
        case .available: String(localized: "Apple reports Private Cloud Compute as available. It needs an entitlement that Apple grants on request, so a build without it is refused when a reply is sent. Rick then answers on this Mac and says so.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
        case .unavailable(.deviceNotEligible): String(localized: "This Mac does not support Apple Intelligence, so Private Cloud Compute is off.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
        case .unavailable(.systemNotReady): String(localized: "Private Cloud Compute is not ready yet. Check Apple Intelligence in System Settings.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
        case .unavailable: String(localized: "Private Cloud Compute is unavailable.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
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

    static let fallbackOffNote = String(localized: "\"If unavailable, use This Mac\" is off, so Rick did not switch.", bundle: .module, comment: "Refers to a Settings toggle by its label")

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
        let list = skipped.joined(separator: ", ")
        if targets.isEmpty && !skipped.isEmpty {
            // This Mac can answer unless a picture it cannot read is in the way, so the toggle is blamed only when it is what removed this Mac from the chain.
            let cause = !fallbackToLocal && (!need.images || localSeesImages) ? Self.fallbackOffNote : String(localized: "Nothing available can read the attached picture, because the model on this Mac cannot see images.", bundle: .module, comment: "Chat error banner")
            return Plan(targets: [], notice: "", refusal: String(localized: "Not using \(list). \(cause)", bundle: .module, comment: "Chat error banner; the first argument lists skipped models, the second is the reason"))
        }
        let answering = targets.first?.name ?? RouteTarget.local.name
        let notice = skipped.isEmpty ? "" : String(localized: "Not using \(list). Answering with \(answering) instead.", bundle: .module, comment: "Notice shown above a reply; the first argument lists skipped models, the second names the model that answered")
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
        ModelCatalog.traits(provider, modelID(provider)).images
            ?? (baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.acceptsImages == true)
    }

    /// The level a request to a provider asks for: the one Settings holds if the chosen model has it, else the quickest the model takes.
    /// That is `off`, else `low`, else `default` (nothing sent), so no provider thinks longer than the person asked.
    func effort(_ provider: CloudProvider) -> Effort {
        let levels = Effort.levels(provider: provider.rawValue, modelID: modelID(provider))
        if let level = efforts[provider.rawValue].flatMap(Effort.init(rawValue:)), level != .default, levels.contains(level) { return level }
        return Effort.quickest(of: levels)
    }

    private func unusable(_ target: RouteTarget) -> String? {
        switch target {
        case .local: nil
        case .apple: appleSeesImages() ? nil : String(localized: "it cannot read images here", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)")
        case .pcc:
            !online() ? String(localized: "offline", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : health.isDown(target) ? String(localized: "it failed earlier", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : !pccReady() ? String(localized: "not available on this Mac", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : preference == .pcc || consent.privateCloud ? nil : String(localized: "waiting for your OK", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)")
        case .cloud(let provider):
            !online() ? String(localized: "offline", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : provider.keyRequired && !hasKey(provider) ? String(localized: "no API key", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : baseURL(provider) == nil ? String(localized: "no server address", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : modelID(provider).isEmpty ? String(localized: "no model chosen", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : !consent.granted(provider) ? String(localized: "waiting for your OK", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : health.isDown(target) ? String(localized: "it was rejecting or limiting requests", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : nil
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
            var backend = Self.overNetwork(LocalBackend(model: Self.recording(model, box, "pcc"), contextSize: try await model.contextSize, generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
            backend.provider = "Apple"
            return backend
        case .cloud(let provider):
            guard let base = baseURL(provider) else { throw CloudBlock.noAddress(provider) }
            let id = modelID(provider), transport = transport(provider), label = "\(provider.rawValue) \(id)"
            guard !id.isEmpty else { throw CloudBlock.noModel(provider) }
            let contextSize = await contextTokens(provider)
            let model: any LanguageModel = switch provider {
            case .anthropic, .minimax: Self.recording(AnthropicModel(transport: transport, modelID: id, baseURL: base, dialect: provider == .minimax ? .minimax : .anthropic, effort: effort(provider), stablePrefix: contextSize >= SystemPrompt.largeFrom), box, label)
            case .google: Self.recording(GoogleModel(transport: transport, modelID: id, effort: effort(provider), learned: learned), box, label)
            case .openai: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: .openAI, learned: learned, effort: effort(provider), vision: seesImages(provider)), box, label)
            case .openrouter: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: OpenAIQuirks(effortObject: true, cachesAnthropic: true), learned: learned, effort: effort(provider), vision: seesImages(provider)), box, label)
            case .custom: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: OpenAIQuirks(echoesReasoning: base.host()?.localizedCaseInsensitiveContains("deepseek") == true), learned: learned, effort: effort(provider), vision: seesImages(provider)), box, label)
            }
            var backend = Self.overNetwork(LocalBackend(model: model, contextSize: contextSize, generationOptions: GenerationOptions(), tokenCount: { Wire.estimate($0, $1) }))
            backend.replyCeiling = backend.contextSize / 4
            if firstLineTimeout(provider) == CloudTransport.firstLineTimeout { backend.modelStall = Self.cloudKeepAliveStall }
            backend.provider = provider.company
            return backend
        }
    }

    /// Consent and the key are checked each time the transport is used, so a withdrawn consent or a replaced key applies at once. A provider that needs no key sends none.
    private func transport(_ provider: CloudProvider) -> CloudTransport {
        CloudTransport(session: session, firstLineTimeout: firstLineTimeout(provider)) { [consent, keychain] in
            guard consent.granted(provider) else { throw CloudBlock.noConsent(provider) }
            if let key = try keychain.read(provider.rawValue), !key.isEmpty { return key }
            guard !provider.keyRequired else { throw CloudBlock.noKey(provider) }
            return ""
        }
    }

    /// Anthropic and OpenRouter send a ping or keep-alive at once, so a late first line is a stall. Chat Completions, Gemini and MiniMax (its pings are unverified)
    /// send nothing before the first chunk, which reasoning or a long prefill can delay: only their quickest setting is cut off, and later than the others.
    private func firstLineTimeout(_ provider: CloudProvider) -> Duration? {
        switch provider {
        case .custom: nil
        case .anthropic, .openrouter: CloudTransport.firstLineTimeout
        case .openai, .google, .minimax:
            effort(provider) == Effort.quickest(of: Effort.levels(provider: provider.rawValue, modelID: modelID(provider))) ? CloudTransport.silentFirstLineTimeout : nil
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
        await listing(provider, refresh: refresh).models
    }

    /// `listedModels`, with whether the provider gave the list or these are its built-in names.
    public func listing(_ provider: CloudProvider, refresh: Bool = false) async -> ModelListing {
        guard online(), consent.granted(provider), let base = baseURL(provider) else { return ModelListing(models: provider.models.map { ListedModel(id: $0) }, read: false) }
        return await catalog.listing(of: provider, at: base, transport: transport(provider), refresh: refresh)
    }

    /// Reads the model list of every provider a turn could be sent to, so the first turn does not wait on it. Providers without consent or a key are skipped.
    /// `retryingFailures` also asks again for lists that could not be read, which the router otherwise leaves alone for a few minutes.
    public func prefetchModels(retryingFailures: Bool = false) async {
        if retryingFailures { catalog.forgetFailures() }
        let providers: [CloudProvider] = switch preference {
        case .cloud(let provider): [provider]
        case .auto: CloudProvider.allCases
        case .local, .pcc: []
        }
        await withTaskGroup(of: Void.self) { group in
            for provider in providers where consent.granted(provider) && (!provider.keyRequired || hasKey(provider)) { group.addTask { _ = await listedModels(provider) } }
        }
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

    private static func recording(_ model: some LanguageModel, _ box: FailureBox, _ label: String) -> any LanguageModel { RecordedModel(base: model, box: box, label: label) }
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
    struct Config: Hashable, Sendable { var base: Base.Executor.Configuration; var box: FailureBox; var label: String }
    typealias Executor = RecordedExecutor<Base>
    var base: Base
    var box: FailureBox
    var label: String
    var capabilities: LanguageModelCapabilities { base.capabilities }
    var executorConfiguration: Config { Config(base: base.executorConfiguration, box: box, label: label) }
}

struct RecordedExecutor<Base: LanguageModel>: LanguageModelExecutor {
    typealias Configuration = RecordedModel<Base>.Config
    typealias Model = RecordedModel<Base>
    let inner: Base.Executor
    let box: FailureBox
    let label: String
    init(configuration: Configuration) throws { inner = try Base.Executor(configuration: configuration.base); box = configuration.box; label = configuration.label }

    func prewarm(model: Model, transcript: Transcript) { inner.prewarm(model: model.base, transcript: transcript) }

    func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        RickLog.info("model round on \(label), tools \(request.enabledToolDefinitions.count), mode \(request.generationOptions.toolCallingMode.map { "\($0)" } ?? "default")\(TurnTag.logSuffix)")
        do { try await inner.respond(to: request, model: model.base, streamingInto: channel); box.record(nil); box.finishedRound(offeringTools: !request.enabledToolDefinitions.isEmpty && request.generationOptions.toolCallingMode != .disallowed) }
        catch { box.record(error); throw error }
    }
}
