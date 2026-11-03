import Foundation
import RChat
import os

/// One model a provider says it serves, with the context window when the provider reports one.
public struct ListedModel: Hashable, Sendable, Identifiable {
    public var id: String
    public var contextTokens: Int?
    /// Whether the provider says the model reads images, or nil when its list does not say. OpenRouter lists `architecture.input_modalities`.
    public var acceptsImages: Bool?
    public init(id: String, contextTokens: Int? = nil, acceptsImages: Bool? = nil) { self.id = id; self.contextTokens = contextTokens; self.acceptsImages = acceptsImages }
}

/// What providers say they serve, read once per provider and address and kept for the life of the process.
public final class CloudModelList: Sendable {
    public static let shared = CloudModelList()
    private let lists = OSAllocatedUnfairLock(initialState: [String: [ListedModel]]())
    /// A provider that keeps answering `has_more` is not followed past this many pages.
    private static let pageLimit = 10
    public init() {}

    private static func slot(_ provider: CloudProvider, _ base: URL) -> String { "\(provider.rawValue) \(base.absoluteString)" }

    /// The models a provider listed earlier, or nil before any listing. Never touches the network.
    func remembered(_ provider: CloudProvider, _ base: URL) -> [ListedModel]? { lists.withLock { $0[Self.slot(provider, base)] } }

    /// The provider's own list, sorted and without repeats, or its built-in names when the list cannot be read.
    /// A failure is not remembered, so the next call asks again. The key comes from `transport`, which also withholds it without consent.
    /// O(n log n) in the number of models; a page is parsed as it arrives and nothing else is kept.
    func models(of provider: CloudProvider, at base: URL, transport: CloudTransport, refresh: Bool) async -> [ListedModel] {
        let slot = Self.slot(provider, base)
        if !refresh, let known = lists.withLock({ $0[slot] }) { return known }
        guard let key = try? transport.apiKey(), let found = try? await fetch(provider, base, key: key, session: transport.session), !found.isEmpty else {
            return provider.models.map { ListedModel(id: $0) }
        }
        lists.withLock { $0[slot] = found }
        return found
    }

    private func fetch(_ provider: CloudProvider, _ base: URL, key: String, session: URLSession) async throws -> [ListedModel] {
        var found: [String: ListedModel] = [:]
        var cursor: String?
        for _ in 0..<Self.pageLimit {
            var http = URLRequest(url: Self.url(provider, base, cursor: cursor), timeoutInterval: 15)
            switch provider.wire {
            case .anthropic: (provider == .minimax ? AnthropicDialect.minimax : .anthropic).authenticate(&http, key: key)
            case .google: http.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .openAIChat: if !key.isEmpty { http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            }
            let (data, response) = try await session.data(for: http)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
                  let page = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HTTPFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 502, message: "") }
            for model in Self.entries(provider, page) { found[model.id] = ListedModel(id: model.id, contextTokens: found[model.id]?.contextTokens ?? model.contextTokens, acceptsImages: found[model.id]?.acceptsImages ?? model.acceptsImages) }
            cursor = Self.next(provider, page)
            if cursor == nil { break }
        }
        return found.values.sorted { ($0.id.lowercased(), $0.id) < ($1.id.lowercased(), $1.id) }
    }

    private static func url(_ provider: CloudProvider, _ base: URL, cursor: String?) -> URL {
        var url = switch provider.wire {
        case .anthropic: base.appending(components: "v1", "models")
        case .google: base.appending(components: "v1beta", "models")
        case .openAIChat: base.appending(components: "models")
        }
        switch provider.wire {
        case .anthropic: url.append(queryItems: [URLQueryItem(name: "limit", value: "1000")] + (cursor.map { [URLQueryItem(name: "after_id", value: $0)] } ?? []))
        case .google: url.append(queryItems: [URLQueryItem(name: "pageSize", value: "1000")] + (cursor.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? []))
        case .openAIChat: break
        }
        return url
    }

    /// The cursor for the page after `page`, or nil on the last one.
    private static func next(_ provider: CloudProvider, _ page: [String: Any]) -> String? {
        switch provider.wire {
        case .anthropic: page["has_more"] as? Bool == true ? page["last_id"] as? String : nil
        case .google: (page["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        case .openAIChat: nil
        }
    }

    private static let contextFields = ["context_length", "max_model_len", "context_window", "max_context_length", "max_input_tokens"]
    /// Models Chat Completions cannot serve: the `-pro` ones outright, and GPT-6.1 and GPT-6 Astra when tools are sent (developers.openai.com model pages, read 2026-11-02).
    static func responsesOnly(_ id: String, tools: Bool = true) -> Bool {
        let id = id.lowercased()
        return id.hasSuffix("-pro") || id.contains("-pro-") || tools && (id.hasPrefix("gpt-6.1") || id.hasPrefix("gpt-6-astra"))
    }

    /// OpenAI's list also holds embeddings, speech, images and models that only the Responses API serves; these are the names that are not for chat.
    private static func isOpenAIChat(_ id: String) -> Bool {
        (id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-") || id.contains(/^o\d/)) && !responsesOnly(id) && !["embedding", "whisper", "tts", "dall-e", "moderation", "image", "audio", "realtime", "transcribe", "sora", "codex", "search-preview"].contains { id.contains($0) }
    }

    private static func entries(_ provider: CloudProvider, _ page: [String: Any]) -> [ListedModel] {
        switch provider.wire {
        case .google:
            return (page["models"] as? [[String: Any]] ?? []).compactMap { entry in
                guard (entry["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true, let name = entry["name"] as? String else { return nil }
                return ListedModel(id: name.hasPrefix("models/") ? String(name.dropFirst(7)) : name, contextTokens: entry["inputTokenLimit"] as? Int)
            }
        case .anthropic, .openAIChat:
            return (page["data"] as? [[String: Any]] ?? []).compactMap { entry in
                guard let id = entry["id"] as? String, !id.isEmpty, provider != .openai || isOpenAIChat(id) else { return nil }
                let modalities = (entry["architecture"] as? [String: Any])?["input_modalities"] as? [String]
                return ListedModel(id: id, contextTokens: contextFields.lazy.compactMap { entry[$0] as? Int }.first, acceptsImages: modalities?.contains("image"))
            }
        }
    }
}
