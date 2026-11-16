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
public enum RoutePreference: Sendable, Hashable {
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

/// One line of the model chain Settings stores: `local`, `pcc`, `auto`, or a provider with an optional model that replaces the provider's chosen one for this line.
public struct ChainEntry: Hashable, Sendable {
    public var route: RoutePreference
    public var model: String?
    public init(route: RoutePreference, model: String? = nil) { self.route = route; self.model = model }

    /// Nil for a word that names nothing, so a typo is dropped instead of answered on this Mac.
    public init?(setting: String) {
        let parts = setting.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1, let route = ["local": RoutePreference.local, "pcc": .pcc, "auto": .auto][parts[0]] { self.init(route: route) }
        else if let provider = CloudProvider(rawValue: parts[0]) { self.init(route: .cloud(provider), model: parts.count == 2 && !parts[1].isEmpty ? parts[1] : nil) }
        else { return nil }
    }

    public var setting: String { route.setting + (model.map { ":" + $0 } ?? "") }
}

/// A target as one step of a plan: a provider's model other than the chosen one is its own hop, so it fails and cools down on its own.
public struct Hop: Hashable, Sendable {
    public var target: RouteTarget
    public var model: String?
    public init(_ target: RouteTarget, model: String? = nil) { self.target = target; self.model = model }
    public var name: String { model.map { "\(target.name) \($0)" } ?? target.name }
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

/// Hops that failed, and until when. A key the provider rejected stays down until the key changes; a limit, an empty account or an outage, for a while.
public final class RouteHealth: Sendable {
    public static let cooldown = Duration.seconds(300)
    public static let untilFixed = Duration.seconds(31_536_000)
    private static let outOfCredit = Duration.seconds(3_600)
    private static let shortestLimit = Duration.seconds(60)
    private let down = OSAllocatedUnfairLock(initialState: [Hop: ContinuousClock.Instant]())
    public init() {}
    public func fail(_ hop: Hop, for duration: Duration) { down.withLock { $0[hop] = .now + duration } }
    public func fail(_ target: RouteTarget, for duration: Duration) { fail(Hop(target), for: duration) }
    /// The failures that move a turn to the next hop.
    static let fallsBack: Set<ErrorClass> = [.auth, .billing, .modelNotFound, .rateLimited, .retryable, .fatal]
    /// Marks `hop` down for as long as a failure of this class lasts: until the key or model changes for a rejected key or a missing model, an hour without credit,
    /// the provider's own wait (at least a minute) for a limit, a cooldown otherwise.
    func fail(_ hop: Hop, after kind: ErrorClass, retryAfter: Duration? = nil) {
        let duration = switch kind {
        case .auth, .modelNotFound: Self.untilFixed
        case .fatal where hop.target == .pcc: Self.untilFixed
        case .billing: Self.outOfCredit
        case .rateLimited: min(max(retryAfter ?? .zero, Self.shortestLimit), Self.outOfCredit)
        default: Self.cooldown
        }
        fail(hop, for: duration)
    }
    func fail(_ target: RouteTarget, after kind: ErrorClass) { fail(Hop(target), after: kind) }
    /// Clears every hop of `target`, whichever model it named.
    public func reset(_ target: RouteTarget) { down.withLock { $0 = $0.filter { $0.key.target != target } } }
    public func isDown(_ hop: Hop) -> Bool { down.withLock { $0[hop].map { $0 > .now } ?? false } }
    public func isDown(_ target: RouteTarget) -> Bool { isDown(Hop(target)) }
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

/// Picks where a reply is generated, from the chain the person set. Only a chain that names This Mac keeps answering when providers fail; offline is the one exception.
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

    public var chain: [ChainEntry]
    public var consent: ConsentLedger
    public var health: RouteHealth
    public var hasKey: @Sendable (CloudProvider) -> Bool
    public var pccReady: @Sendable () -> Bool = { Self.pccEntitled && Self.pcc.isAvailable }
    public var appleSeesImages: @Sendable () -> Bool = { AppleSystemModel.status.isAvailable && AppleSystemModel.supportsImages }
    public var online: @Sendable () -> Bool = { Reachability.shared.isOnline }
    public var models: [String: String] = [:]
    /// Whether this Mac's model can answer, for the offline last resort.
    public var localAvailable: @Sendable () -> Bool = { AppleSystemModel.status.isAvailable }
    /// Work no one waits on between rounds, which is not worth the dearer one hour cache write.
    public var machinePaced = false
    /// Thinking level per provider rawValue, as Settings stores it.
    public var efforts: [String: String] = [:]
    /// Settings' `aux_models`; the `vision` slot says where a request with images is read.
    public var auxModels: [String: String] = [:]
    /// Server address per provider; only `custom` reads it.
    public var baseURLs: [String: String] = [:]
    public var catalog = CloudModelList.shared
    var learned = LearnedQuirks.shared
    public var keychain = CloudProvider.keychain
    public var session = URLSession.shared

    public init(preference: RoutePreference, consent: ConsentLedger, health: RouteHealth, models: [String: String] = [:], baseURLs: [String: String] = [:], keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared, hasKey: (@Sendable (CloudProvider) -> Bool)? = nil) {
        self.init(chain: [ChainEntry(route: preference)], consent: consent, health: health, models: models, baseURLs: baseURLs, keychain: keychain, session: session, hasKey: hasKey)
    }

    public init(chain: [ChainEntry], consent: ConsentLedger, health: RouteHealth, models: [String: String] = [:], baseURLs: [String: String] = [:], keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared, hasKey: (@Sendable (CloudProvider) -> Bool)? = nil) {
        self.chain = chain; self.consent = consent; self.health = health; self.models = models; self.baseURLs = baseURLs; self.keychain = keychain; self.session = session
        self.hasKey = hasKey ?? { (try? keychain.read($0.rawValue)) != nil }
    }

    /// Yields each time the network comes back after being down and has stayed up for `settle`. Starts with the network as it is now.
    public static func networkReturns(settle: Duration = .seconds(3)) -> AsyncStream<Void> { Reachability.returns(Reachability.shared.changes(), settle: settle) }

    /// Whether this build carries Apple's Private Cloud Compute entitlement. Without it every model created here prewarms a session that Apple refuses, so nothing may touch `pcc` until this says yes.
    static let pccEntitled = SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.developer.private-cloud-compute" as CFString, nil) } as? Bool == true
    /// One model for the process, because each one creates sessions of its own.
    static let pcc = PrivateCloudComputeLanguageModel()

    /// What Settings tells the user about Apple's cloud model, including why it can still be refused. Read once, since Settings asks on every render.
    public static let pccNote: String = {
        guard pccEntitled else { return String(localized: "Private Cloud Compute is unavailable because this build of Rick does not have Apple's Private Cloud Compute entitlement, which Apple grants on request. Rick skips it and moves to the next model in your list.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute") }
        return switch pcc.availability {
        case .available: String(localized: "Apple reports Private Cloud Compute as available. It needs an entitlement that Apple grants on request, so a build without it is refused when a reply is sent. Rick then moves to the next model in your list and says so.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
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
            self.init(tokens: Int(RickLimits.Tokens.tokens(characters: Double(words))) + pictures * Int(Wire.imageTokens), images: pictures > 0)
        }
    }

    public struct Plan: Equatable, Sendable {
        public var hops: [Hop]
        public var targets: [RouteTarget] { hops.map(\.target) }
        /// A plain account of every hop skipped before the first usable one, or empty when the first choice is used.
        public var notice: String
        /// Why a turn cannot run, or empty. Set when no hop is usable and none of them is This Mac.
        public var refusal = ""
    }

    static let addLocalNote = String(localized: "Add This Mac to the fallback list in Settings to keep working when providers fail.", bundle: .module, comment: "Refers to a Settings list")
    private static let offlineReason = String(localized: "offline", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)")

    /// The router as `hop` asks for it: the provider's model of that line instead of the chosen one.
    func using(_ hop: Hop) -> ModelRouter {
        guard case .cloud(let provider) = hop.target, let model = hop.model else { return self }
        var router = self
        router.models[provider.rawValue] = model
        return router
    }

    /// The context window a target answers with. `local` stands in when Private Cloud Compute does not report one.
    public func window(of hop: Hop, local: Int) async -> Int { await using(hop).window(of: hop.target, local: local) }

    public func window(of target: RouteTarget, local: Int) async -> Int {
        switch target {
        case .local: local
        case .apple: LocalBackend.apple.contextSize
        case .pcc: Self.pccEntitled ? (try? await Self.pcc.contextSize) ?? local : local
        case .cloud(let provider): await contextTokens(provider)
        }
    }

    /// The chain in order, with `auto` standing for every provider that has a key and consent and is not named elsewhere in the chain.
    /// Private Cloud Compute answers only where the chain names it, so an unconsented request never reaches it.
    /// Hops that cannot be used are skipped and named. When the network is down and that is all that stands in the way, This Mac answers rather than nothing.
    public func plan(_ need: Need, localWindow: Int, localSeesImages: Bool) -> Plan {
        let span = Perf.begin(.modelPlan)
        defer { Perf.end(span) }
        let named = Set(chain.compactMap { if case .cloud(let provider) = $0.route { provider } else { nil } })
        var hops = chain.flatMap { entry -> [Hop] in
            switch entry.route {
            case .local: [Hop(.local)]
            case .pcc: [Hop(.pcc)]
            case .cloud(let provider): [Hop(.cloud(provider), model: entry.model)]
            case .auto: CloudProvider.allCases.filter { !named.contains($0) && consent.granted($0) && (!$0.keyRequired || hasKey($0)) }.map { Hop(.cloud($0)) }
            }
        }
        if need.images { hops = readingImages(hops, localSeesImages: localSeesImages) }
        var seen = Set<Hop>()
        hops = hops.filter { seen.insert($0).inserted }
        var skipped: [String] = [], usable: [Hop] = [], onlyOffline = true
        for hop in hops {
            if let reason = unusable(hop) {
                onlyOffline = onlyOffline && reason == Self.offlineReason
                if usable.isEmpty { skipped.append("\(hop.name) (\(reason))") }
            } else { usable.append(hop) }
        }
        let list = skipped.joined(separator: ", ")
        if usable.isEmpty {
            let last = Hop(need.images && !localSeesImages ? .apple : .local)
            if !hops.isEmpty && onlyOffline && !online() && (last.target == .local ? localAvailable() : appleSeesImages()) {
                return Plan(hops: [last], notice: String(localized: "You’re offline. Model fallback: using this Mac.", bundle: .module, comment: "Notice shown above a reply"))
            }
            // A picture the model on this Mac cannot read is what stops a chain that already ends there.
            let cause = need.images && !localSeesImages ? String(localized: "Nothing available can read the attached picture, because the model on this Mac cannot see images.", bundle: .module, comment: "Chat error banner") : Self.addLocalNote
            let why = hops.isEmpty ? String(localized: "No model is ready. Add a provider key or This Mac to the model list in Settings.", bundle: .module, comment: "Chat error banner") : String(localized: "Not using \(list). \(cause)", bundle: .module, comment: "Chat error banner; the first argument lists skipped models, the second is the reason")
            return Plan(hops: [], notice: "", refusal: why)
        }
        let notice = skipped.isEmpty ? "" : String(localized: "Not using \(list). Answering with \(usable[0].name) instead.", bundle: .module, comment: "Notice shown above a reply; the first argument lists skipped models, the second names the model that answered")
        return Plan(hops: usable, notice: notice)
    }

    /// A request with images goes where the `vision` slot says, with the chain's own hops that can read them behind it. `same` keeps the chain's hops that can read them
    /// and puts Apple Intelligence in place of those that cannot.
    private func readingImages(_ hops: [Hop], localSeesImages: Bool) -> [Hop] {
        let kept = hops.filter { reads($0, localSeesImages: localSeesImages) }
        let explicit: Hop? = switch HelperChoice(setting: auxModels[AuxSlot.vision.rawValue] ?? "same") {
        case .same: nil
        case .local: Hop(.apple)
        case .pcc: Hop(.pcc)
        case .cloud(let provider, let model): Hop(.cloud(provider), model: model.isEmpty ? nil : model)
        }
        if let explicit { return [reads(explicit, localSeesImages: localSeesImages) ? explicit : Hop(.apple)] + kept }
        return kept.count < hops.count ? kept + [Hop(.apple)] : kept
    }

    private func reads(_ hop: Hop, localSeesImages: Bool) -> Bool {
        switch hop.target {
        case .local: localSeesImages
        case .apple: true
        case .pcc: Self.pccEntitled && Self.pcc.capabilities.contains(.vision)
        case .cloud(let provider): using(hop).seesImages(provider)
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

    private func unusable(_ hop: Hop) -> String? {
        switch hop.target {
        case .local: nil
        case .apple: appleSeesImages() ? nil : String(localized: "it cannot read images here", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)")
        case .pcc:
            !online() ? Self.offlineReason : health.isDown(hop) ? String(localized: "it failed earlier", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : !pccReady() ? String(localized: "not available on this Mac", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : nil
        case .cloud(let provider):
            // A server on this Mac or its network answers without the internet.
            !online() && baseURL(provider)?.host().map(CloudProvider.isOnNetwork) != true ? Self.offlineReason : provider.keyRequired && !hasKey(provider) ? String(localized: "no API key", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : baseURL(provider) == nil ? String(localized: "no server address", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : using(hop).modelID(provider).isEmpty ? String(localized: "no model chosen", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : !consent.granted(provider) ? String(localized: "waiting for your OK", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : health.isDown(hop) ? String(localized: "it was rejecting or limiting requests", bundle: .module, comment: "Why a model was skipped, in the parentheses of a notice such as: Not using X (offline)") : nil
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
            var backend = Self.overNetwork(LocalBackend(model: Self.recording(model, box, "pcc"), contextSize: try await model.contextSize, generationOptions: GenerationOptions(), tokenCount: { [estimate = TranscriptTokens()] in estimate.estimate($0, $1) }))
            backend.provider = "Apple"
            return backend
        case .cloud(let provider):
            guard let base = baseURL(provider) else { throw CloudBlock.noAddress(provider) }
            let id = modelID(provider), transport = transport(provider), label = "\(provider.rawValue) \(id)"
            guard !id.isEmpty else { throw CloudBlock.noModel(provider) }
            let contextSize = await contextTokens(provider)
            let profile = provider.profile
            var quirks = profile.quirks
            if provider == .custom && base.host()?.localizedCaseInsensitiveContains("deepseek") == true { quirks.echoesReasoning = true }
            let wire = profile.wire == .openAIChat && ModelCatalog.traits(provider, id).responsesOnlyWithTools ? CloudWire.openAIResponses : profile.wire
            let ttl: CacheTTL = profile.longCache && contextSize >= SystemPrompt.largeFrom && !machinePaced ? .hour : .fiveMinutes
            let model: any LanguageModel = switch wire {
            case .anthropic: Self.recording(AnthropicModel(transport: transport, modelID: id, baseURL: base, dialect: profile.dialect, effort: effort(provider), ttl: ttl), box, label)
            case .google: Self.recording(GoogleModel(transport: transport, modelID: id, effort: effort(provider), learned: learned), box, label)
            case .openAIResponses: Self.recording(OpenAIResponsesModel(transport: transport, modelID: id, baseURL: base, effort: effort(provider), vision: seesImages(provider)), box, label)
            case .openAIChat: Self.recording(OpenAIChatModel(transport: transport, modelID: id, baseURL: base, quirks: quirks, learned: learned, effort: effort(provider), ttl: ttl, vision: seesImages(provider)), box, label)
            }
            var backend = Self.overNetwork(LocalBackend(model: model, contextSize: contextSize, generationOptions: GenerationOptions(), tokenCount: { [estimate = TranscriptTokens()] in estimate.estimate($0, $1) }))
            backend.replyCeiling = RickLimits.Context.replyCeiling(window: backend.contextSize)
            if firstLineTimeout(provider) == CloudTransport.firstLineTimeout { backend.modelStall = Self.cloudKeepAliveStall }
            backend.provider = profile.company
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

    private func firstLineTimeout(_ provider: CloudProvider) -> Duration? {
        switch provider.profile.stall {
        case .none: nil
        case .keepAlive: CloudTransport.firstLineTimeout
        case .silent: effort(provider) == Effort.quickest(of: Effort.levels(provider: provider.rawValue, modelID: modelID(provider))) ? CloudTransport.silentFirstLineTimeout : nil
        }
    }

    func baseURL(_ provider: CloudProvider) -> URL? { provider.baseURL(entered: baseURLs[provider.rawValue]) }

    /// What the provider lists for the chosen model, else the provider's default. Capped at the working budget. The first call for a provider
    /// reads the list, which `listedModels` skips without consent or while offline and remembers once it has it.
    func contextTokens(_ provider: CloudProvider) async -> Int {
        _ = await listedModels(provider)
        let listed = baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.contextTokens.flatMap { $0 > 0 ? $0 : nil }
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
        let providers = Set(chain.flatMap { entry -> [CloudProvider] in
            switch entry.route {
            case .cloud(let provider): [provider]
            case .auto: CloudProvider.allCases
            case .local, .pcc: []
            }
        })
        await withTaskGroup(of: Void.self) { group in
            for provider in providers where consent.granted(provider) && (!provider.keyRequired || hasKey(provider)) { group.addTask { _ = await listedModels(provider) } }
        }
    }

    func modelID(_ provider: CloudProvider) -> String { models[provider.rawValue] ?? provider.defaultModel }

    public func recorded(_ hop: Hop) -> (model: String, provider: String)? { using(hop).recorded(hop.target) }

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
