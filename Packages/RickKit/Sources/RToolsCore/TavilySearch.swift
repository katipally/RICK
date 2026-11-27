import Foundation
import RChat
import RHome

/// Tavily's Search API on the person's own key, for a model whose provider has no search Rick can use.
/// Source: docs.tavily.com/documentation/api-reference/endpoint/search and tavily.com/terms, read 2026-11-26. `basic` depth costs one credit a search.
public struct TavilySearch: SearchBackend {
    public static let keychain = Keychain.keys(service: "com.katipally.rick.search-keys")
    public static let account = "tavily"
    static let endpoint = URL(string: "https://api.tavily.com/search")!

    public let name = "Tavily"
    let key: String
    let fetcher: any Fetching

    package init(key: String, fetcher: any Fetching) { self.key = key; self.fetcher = fetcher }

    /// The saved key's backend, or nil when there is none. Reads the Keychain (1 to 30 ms), so it runs where the search runs, never on the main actor.
    public static func stored(keychain: Keychain = TavilySearch.keychain, fetcher: any Fetching = LiveFetcher()) -> TavilySearch? {
        guard let key = (try? keychain.read(account))?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return TavilySearch(key: key, fetcher: fetcher)
    }

    public static func save(_ key: String, keychain: Keychain = TavilySearch.keychain) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ChatError.invalidRequest("Enter a Tavily API key.") }
        try keychain.save(key, for: account)
    }

    public static func forget(keychain: Keychain = TavilySearch.keychain) throws { try keychain.delete(account) }

    public func results(for query: String, count: Int) async throws -> [SearchResult] {
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        // `search_depth` is explicit: left to `auto_parameters` it may pick `advanced`, which costs two credits.
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "max_results": min(max(count, 1), 20), "search_depth": "basic", "include_answer": false] as [String: Any])
        let page: FetchedPage
        do { page = try await fetcher.fetch(request, maxBytes: 2_000_000) }
        catch let error as TransientFetchError { throw SearchFailure.failed(service: name, reason: error.message) }
        catch let error as HostUnreachableError { throw SearchFailure.failed(service: name, reason: error.message) }
        catch ChatError.unavailable { throw SearchFailure.offline }
        catch ChatError.invalidRequest(let reason, _) { throw SearchFailure.failed(service: name, reason: reason) }
        guard (200..<300).contains(page.status) else {
            throw SearchFailure.status(page.status, service: name, retryAfter: page.retryAfter, message: Self.message(page.data).replacingOccurrences(of: key, with: "[key]"))
        }
        return try Self.parse(page.data)
    }

    package static func parse(_ data: Data) throws -> [SearchResult] {
        struct Reply: Decodable {
            struct Hit: Decodable { var title: String?, url: String, content: String? }
            var results: [Hit]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw SearchFailure.failed(service: "Tavily", reason: "its answer could not be read.") }
        return reply.results.map { SearchResult(title: $0.title ?? "", url: $0.url, snippet: $0.content ?? "") }
    }

    /// Tavily puts its reason under `detail.error`, or `detail` as text.
    private static func message(_ data: Data) -> String {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (object?["detail"] as? [String: Any])?["error"] as? String ?? object?["detail"] as? String ?? ""
    }
}
