import Foundation
import FoundationModels
import Network
import RChat
import RHome
import Security
import os

/// Providers the user agreed to send data to. The Keychain-reading closure and the router both ask it, so withdrawing applies to the next request.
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


final class Reachability: Sendable {
    static let shared = Reachability()
    private struct State {
        var online = true
        var watchers: [UUID: AsyncStream<Bool>.Continuation] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// `NWPathMonitor` is an `AsyncSequence` of paths (macOS 14 and later): iterating starts it and yields the current path first. It lives as long as the process.
    private init() {
        Task.detached(priority: .utility) { [state] in
            for await path in NWPathMonitor() {
                let online = path.status == .satisfied
                let watchers = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
                    guard state.online != online else { return [] }
                    state.online = online
                    return Array(state.watchers.values)
                }
                for watcher in watchers { watcher.yield(online) }
            }
        }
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


/// Builds the backend of the one selected model. It never chooses a model and never moves a request to another.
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

    /// Nil until the person picks a model.
    public var selection: SelectedModel?
    public var consent: ConsentLedger
    public var hasKey: @Sendable (CloudProvider) -> Bool
    public var pccReady: @Sendable () -> Bool = { Self.pccEntitled && Self.pcc.isAvailable }
    public var online: @Sendable () -> Bool = { Reachability.shared.isOnline }
    /// Work no one waits on between rounds, which is not worth the dearer one hour cache write.
    public var machinePaced = false
    /// A spoken turn: it asks for the quickest level the model has, whatever Settings holds, since someone is waiting on the first word.
    public var quickReasoning = false
    /// Thinking level per provider rawValue, as Settings stores it.
    public var efforts: [String: String] = [:]
    /// Server address per provider; only `custom` reads it.
    public var baseURLs: [String: String] = [:]
    public var catalog = CloudModelList.shared
    var learned = LearnedQuirks.shared
    public var keychain = CloudProvider.keychain
    public var session = URLSession.shared

    public init(selection: SelectedModel?, consent: ConsentLedger, baseURLs: [String: String] = [:], keychain: Keychain = CloudProvider.keychain, session: URLSession = .shared, hasKey: (@Sendable (CloudProvider) -> Bool)? = nil) {
        self.selection = selection; self.consent = consent; self.baseURLs = baseURLs; self.keychain = keychain; self.session = session
        self.hasKey = hasKey ?? { (try? keychain.read($0.rawValue)) != nil }
    }

    /// Whether this Mac has a network path now, then each change.
    public static func networkChanges() -> AsyncStream<Bool> { Reachability.shared.changes() }

    /// Yields each time the network comes back after being down and has stayed up for `settle`. Starts with the network as it is now.
    public static func networkReturns(settle: Duration = .seconds(3)) -> AsyncStream<Void> { Reachability.returns(Reachability.shared.changes(), settle: settle) }

    /// Whether this build carries Apple's Private Cloud Compute entitlement. Without it every model created here prewarms a session that Apple refuses, so nothing may touch `pcc` until this says yes.
    #if os(macOS)
    static let pccEntitled = SecTaskCreateFromSelf(nil).flatMap { SecTaskCopyValueForEntitlement($0, "com.apple.developer.private-cloud-compute" as CFString, nil) } as? Bool == true
    #else
    static let pccEntitled = false
    #endif
    /// One model for the process, because each one creates sessions of its own.
    static let pcc = PrivateCloudComputeLanguageModel()

    /// What Settings tells the user about Apple's cloud model, including why it can still be refused. Read once, since Settings asks on every render.
    public static let pccNote: String = {
        guard pccEntitled else { return String(localized: "Private Cloud Compute is unavailable because this build of Rick does not have Apple's Private Cloud Compute entitlement, which Apple grants on request.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute") }
        return switch pcc.availability {
        case .available: String(localized: "Apple reports Private Cloud Compute as available. It needs an entitlement that Apple grants on request, so a build without it is refused when a reply is sent.", bundle: .module, comment: "Settings note about Apple Private Cloud Compute")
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

    /// Why the selected model cannot take a request now, from what is already known: no network call. Nil when it can.
    public func blocker() -> ModelFailure? {
        switch selection {
        case nil: return .noModelSelected
        case .apple?:
            let status = AppleSystemModel.status
            return status.isAvailable ? nil : .notReady(status.detail)
        case .pcc?:
            return pccReady() ? nil : .notReady(Self.pccNote)
        case .cloud(let provider, _)?:
            if provider.keyRequired && !hasKey(provider) { return .notReady(CloudBlock.noKey(provider).localizedDescription) }
            if baseURL(provider) == nil { return .notReady(CloudBlock.noAddress(provider).localizedDescription) }
            if !consent.granted(provider) { return .notReady(CloudBlock.noConsent(provider).localizedDescription) }
            // A server on this Mac or its network answers without the internet.
            if !online() && baseURL(provider)?.host().map(CloudProvider.isOnNetwork) != true { return ErrorClassifier.offline(model: selection?.name ?? "") }
            return nil
        }
    }

    /// What the selected model can do, or nil with none selected. `local` stands in for the window Apple's on-device model reports, which is known without loading anything.
    public func capabilities(local window: Int, localSeesImages: Bool) async -> ModelCapabilities? {
        switch selection {
        case nil: return nil
        case .apple?: return ModelCapabilities(window: window, vision: localSeesImages)
        case .pcc?: return ModelCapabilities(window: Self.pccEntitled ? (try? await Self.pcc.contextSize) ?? window : window, vision: Self.pccEntitled && Self.pcc.capabilities.contains(.vision))
        case .cloud(let provider, let id)?:
            let window = await contextWindow(provider)
            return ModelCapabilities(window: window.tokens, vision: seesImages(provider), tools: ModelCatalog.traits(provider, id).tools ?? true, windowKnown: window.listed)
        }
    }

    /// Whether the selected model of `provider` reads images. A server that does not say is taken not to, so a picture is not sent to a model that would refuse it.
    public func seesImages(_ provider: CloudProvider) -> Bool {
        ModelCatalog.traits(provider, modelID(provider)).images
            ?? (baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.acceptsImages == true)
    }

    /// The level a request to a provider asks for: the one Settings holds if the chosen model has it, else the quickest the model takes.
    /// That is `off`, else `low`, else `default` (nothing sent), so no provider thinks longer than the person asked.
    func effort(_ provider: CloudProvider) -> Effort {
        let levels = Effort.levels(provider: provider.rawValue, modelID: modelID(provider))
        if !quickReasoning, let level = efforts[provider.rawValue].flatMap(Effort.init(rawValue:)), level != .default, levels.contains(level) { return level }
        return Effort.quickest(of: levels)
    }

    /// The backend of the selected model. `box` collects what its provider throws, so a failure keeps its real class. `local` is Apple's on-device model, loaded only when it is the selection.
    func backend(local: DeferredBackend, box: FailureBox = FailureBox()) async throws -> LocalBackend {
        switch selection {
        case nil: throw ModelFailure.noModelSelected
        case .apple?: return await local()
        case .pcc?:
            let model = Self.pcc
            var backend = Self.overNetwork(LocalBackend(model: Self.recording(model, box, "pcc"), contextSize: try await model.contextSize, generationOptions: GenerationOptions(), tokenCount: { [estimate = TranscriptTokens()] in estimate.estimate($0, $1) }))
            backend.provider = "Apple"
            backend.modelName = SelectedModel.pcc.name
            return backend
        case .cloud(let provider, let id)?:
            guard let base = baseURL(provider) else { throw CloudBlock.noAddress(provider) }
            let transport = transport(provider), label = "\(provider.rawValue) \(id)"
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
            var backend = Self.overNetwork(LocalBackend(model: model, contextSize: contextSize, generationOptions: GenerationOptions(), tokenCount: { [estimate = TranscriptTokens(deferring: provider.searchesToolsItself)] in estimate.estimate($0, $1) }))
            backend.replyCeiling = RickLimits.Context.replyCeiling(window: backend.contextSize)
            if firstLineTimeout(provider) == CloudTransport.firstLineTimeout { backend.modelStall = Self.cloudKeepAliveStall }
            backend.provider = profile.company
            backend.metered = true
            backend.modelName = selection?.name
            return backend
        }
    }

    /// Consent and the key are checked each time the transport is used, so a withdrawn consent or a replaced key applies at once. A provider that needs no key sends none.
    func transport(_ provider: CloudProvider) -> CloudTransport {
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

    /// What the provider lists for the selected model, else the provider's assumed window. Capped at the working budget. The first call for a provider
    /// reads the list, which `listedModels` skips without consent or while offline and remembers once it has it.
    func contextTokens(_ provider: CloudProvider) async -> Int { await contextWindow(provider).tokens }

    /// `contextTokens`, with whether the provider reported it or it is the provider's assumed window.
    func contextWindow(_ provider: CloudProvider) async -> (tokens: Int, listed: Bool) {
        _ = await listedModels(provider)
        let listed = baseURL(provider).flatMap { catalog.remembered(provider, $0) }?.first { $0.id == modelID(provider) }?.contextTokens.flatMap { $0 > 0 ? $0 : nil }
        return (min(listed ?? provider.defaultContextTokens, Self.cloudContextTokens), listed != nil)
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

    /// Reads the model list of the selected provider, so the first turn does not wait on it. Skipped without consent or a key.
    /// `retryingFailures` also asks again for a list that could not be read, which the router otherwise leaves alone for a few minutes.
    public func prefetchModels(retryingFailures: Bool = false) async {
        if retryingFailures { catalog.forgetFailures() }
        guard let provider = selection?.provider, consent.granted(provider), !provider.keyRequired || hasKey(provider) else { return }
        _ = await listedModels(provider)
    }

    /// The selected model's id when it is `provider`'s, else empty.
    func modelID(_ provider: CloudProvider) -> String { if case .cloud(provider, let id)? = selection { id } else { "" } }

    /// What a message row records for a reply the selected model wrote.
    public var recorded: (model: String, provider: String)? {
        switch selection {
        case nil: nil
        case .apple?: (AppleSystemModel.identifier, "apple-local")
        case .pcc?: ("apple.private-cloud-compute", ConsentLedger.privateCloudKey)
        case .cloud(let provider, let id)?: (id, provider.rawValue)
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
        RickLog.info("model round on \(label, privacy: .public), tools \(request.enabledToolDefinitions.count), mode \(request.generationOptions.toolCallingMode.map { "\($0)" } ?? "default", privacy: .public)\(TurnTag.logSuffix, privacy: .public)")
        do { try await inner.respond(to: request, model: model.base, streamingInto: channel); box.record(nil); box.finishedRound(offeringTools: !request.enabledToolDefinitions.isEmpty && request.generationOptions.toolCallingMode != .disallowed) }
        catch { box.record(error); throw error }
    }
}
