import Foundation
import RChat
import os

/// One model a provider says it serves, with the context window when the provider reports one.
public struct ListedModel: Hashable, Sendable, Identifiable {
    public var id: String
    public var contextTokens: Int?
    /// Whether the provider says the model reads images, or nil when its list does not say. OpenRouter lists `architecture.input_modalities`.
    public var acceptsImages: Bool?
    /// Whether the provider says the model takes the `tools` parameter, or nil when its list does not say. OpenRouter lists `supported_parameters`.
    public var acceptsTools: Bool?
    public init(id: String, contextTokens: Int? = nil, acceptsImages: Bool? = nil, acceptsTools: Bool? = nil) { self.id = id; self.contextTokens = contextTokens; self.acceptsImages = acceptsImages; self.acceptsTools = acceptsTools }
}

/// A provider's model list, and whether the provider itself gave it. `read` is false for the built-in names that stand in when the provider could not be asked or did not answer.
public struct ModelListing: Sendable, Equatable {
    public var models: [ListedModel]
    public var read: Bool
    public init(models: [ListedModel], read: Bool) { self.models = models; self.read = read }
}

/// What providers say they serve, read once per provider and address and kept for the life of the process.
public final class CloudModelList: Sendable {
    public static let shared = CloudModelList()
    private let lists = OSAllocatedUnfairLock(initialState: [String: [ListedModel]]())
    private let failures = OSAllocatedUnfairLock(initialState: [String: ContinuousClock.Instant]())
    private let reading = OSAllocatedUnfairLock(initialState: [String: Task<ModelListing, Never>]())
    /// A provider that keeps answering `has_more` is not followed past this many pages.
    private static let pageLimit = 10
    /// How long a list that could not be read is not asked for again, so a provider that is down costs one wait instead of one per turn.
    public static let failureMemory = Duration.seconds(180)
    private let failureMemory: Duration
    public init(failureMemory: Duration = CloudModelList.failureMemory) { self.failureMemory = failureMemory }

    private static func slot(_ provider: CloudProvider, _ base: URL) -> String { "\(provider.rawValue) \(base.absoluteString)" }

    /// Lets lists that could not be read be asked for again at once, such as when the network comes back.
    func forgetFailures() { failures.withLock { $0.removeAll() } }

    /// The models a provider listed earlier, or nil before any listing. Never touches the network.
    func remembered(_ provider: CloudProvider, _ base: URL) -> [ListedModel]? { lists.withLock { $0[Self.slot(provider, base)] } }

    /// The provider's own list, sorted and without repeats, or its built-in names when the list cannot be read, and which of the two it is.
    /// A failed read is remembered for `failureMemory`; `refresh` asks again at once. The key comes from `transport`, which also withholds it without consent,
    /// and a missing key is not remembered as a failure, so adding one applies at once. Callers that overlap on one list share a single request, a `refresh` included.
    /// O(n log n) in the number of models; a page is parsed as it arrives and nothing else is kept.
    /// A refresh that fails keeps the last good list in memory but reports `read` false and returns the built-in names.
    func listing(of provider: CloudProvider, at base: URL, transport: CloudTransport, refresh: Bool) async -> ModelListing {
        let slot = Self.slot(provider, base)
        let builtIn = ModelListing(models: provider.models.map { ListedModel(id: $0) }, read: false)
        if !refresh {
            if let known = lists.withLock({ $0[slot] }) { return ModelListing(models: known, read: true) }
            if failures.withLock({ $0[slot] }).map({ $0 > .now }) == true { return builtIn }
        }
        guard let key = try? transport.apiKey() else { return builtIn }
        let read = reading.withLock { (running) -> Task<ModelListing, Never> in
            if let shared = running[slot] { return shared }
            let task = Task<ModelListing, Never> { [self] in
                defer { reading.withLock { $0[slot] = nil } }
                guard let found = try? await fetch(provider, base, key: key, session: transport.session), !found.isEmpty else {
                    failures.withLock { $0[slot] = .now + failureMemory }
                    return builtIn
                }
                lists.withLock { $0[slot] = found }
                return ModelListing(models: found, read: true)
            }
            running[slot] = task
            return task
        }
        let (arrivals, arrive) = AsyncStream.makeStream(of: ModelListing.self)
        Task { arrive.yield(await read.value); arrive.finish() }
        for await found in arrivals { return found }
        return builtIn
    }

    private func fetch(_ provider: CloudProvider, _ base: URL, key: String, session: URLSession) async throws -> [ListedModel] {
        var found: [String: ListedModel] = [:]
        var cursor: String?
        for _ in 0..<Self.pageLimit {
            var http = URLRequest(url: Self.url(provider, base, cursor: cursor), timeoutInterval: 15)
            switch provider.wire {
            case .anthropic: (provider == .minimax ? AnthropicDialect.minimax : .anthropic).authenticate(&http, key: key)
            case .google: http.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .openAIChat, .openAIResponses: if !key.isEmpty { http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            }
            let (data, response) = try await session.data(for: http)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
                  let page = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HTTPFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 502, message: "") }
            for model in Self.entries(provider, page) { found[model.id] = ListedModel(id: model.id, contextTokens: found[model.id]?.contextTokens ?? model.contextTokens, acceptsImages: found[model.id]?.acceptsImages ?? model.acceptsImages, acceptsTools: found[model.id]?.acceptsTools ?? model.acceptsTools) }
            cursor = Self.next(provider, page)
            if cursor == nil { break }
        }
        return found.values.sorted { ($0.id.lowercased(), $0.id) < ($1.id.lowercased(), $1.id) }
    }

    private static func url(_ provider: CloudProvider, _ base: URL, cursor: String?) -> URL {
        var url = switch provider.wire {
        case .anthropic: base.appending(components: "v1", "models")
        case .google: base.appending(components: "v1beta", "models")
        case .openAIChat, .openAIResponses: base.appending(components: "models")
        }
        switch provider.wire {
        case .anthropic: url.append(queryItems: [URLQueryItem(name: "limit", value: "1000")] + (cursor.map { [URLQueryItem(name: "after_id", value: $0)] } ?? []))
        case .google: url.append(queryItems: [URLQueryItem(name: "pageSize", value: "1000")] + (cursor.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? []))
        case .openAIChat, .openAIResponses: break
        }
        return url
    }

    /// The cursor for the page after `page`, or nil on the last one.
    private static func next(_ provider: CloudProvider, _ page: [String: Any]) -> String? {
        switch provider.wire {
        case .anthropic: page["has_more"] as? Bool == true ? page["last_id"] as? String : nil
        case .google: (page["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        case .openAIChat, .openAIResponses: nil
        }
    }

    private static let contextFields = ["context_length", "max_model_len", "context_window", "max_context_length", "max_input_tokens"]
    /// The `-pro` models answer only on the Responses API and pin their own thinking level, which Rick does not drive, so they stay out of the list.
    static func isPro(_ id: String) -> Bool {
        let id = id.lowercased()
        return id.hasSuffix("-pro") || id.contains("-pro-")
    }

    /// OpenAI's list also holds embeddings, speech, images and `-pro` models; these are the names that are not for chat.
    private static func isOpenAIChat(_ id: String) -> Bool {
        (id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-") || ModelCatalog.isOSeries(id)) && !isPro(id) && !["embedding", "whisper", "tts", "dall-e", "moderation", "image", "audio", "realtime", "transcribe", "sora", "codex", "search-preview"].contains { id.contains($0) }
    }

    private static func entries(_ provider: CloudProvider, _ page: [String: Any]) -> [ListedModel] {
        switch provider.wire {
        case .google:
            return (page["models"] as? [[String: Any]] ?? []).compactMap { entry in
                guard (entry["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true, let name = entry["name"] as? String else { return nil }
                return ListedModel(id: name.hasPrefix("models/") ? String(name.dropFirst(7)) : name, contextTokens: entry["inputTokenLimit"] as? Int)
            }
        case .anthropic, .openAIChat, .openAIResponses:
            return (page["data"] as? [[String: Any]] ?? []).compactMap { entry in
                guard let id = entry["id"] as? String, !id.isEmpty, provider != .openai || isOpenAIChat(id) else { return nil }
                let modalities = (entry["architecture"] as? [String: Any])?["input_modalities"] as? [String]
                let supported = entry["supported_parameters"] as? [String]
                return ListedModel(id: id, contextTokens: contextFields.lazy.compactMap { entry[$0] as? Int }.first, acceptsImages: modalities?.contains("image"), acceptsTools: supported?.contains("tools"))
            }
        }
    }
}
