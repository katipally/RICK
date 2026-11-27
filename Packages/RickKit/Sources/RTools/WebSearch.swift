import Foundation
import os
import RChat

/// One web result as every backend gives it back. Titles and snippets lose their addresses, so the trust ledger vouches only for the result's own link.
public struct SearchResult: Equatable, Sendable {
    public var title: String, url: String, snippet: String
    public init(title: String, url: String, snippet: String) {
        self.title = Self.plain(title); self.url = url; self.snippet = Self.plain(snippet)
    }

    private static func plain(_ text: String) -> String {
        text.replacing(/https?:\/\/\S+/, with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// A place `web search` can send a query: the selected model's own provider, or a search service the person keyed.
public protocol SearchBackend: Sendable {
    /// Names the service in a result's header and in Settings.
    var name: String { get }
    /// Up to `count` results for `query`, best first. Failures the model or the person can act on are `SearchFailure`.
    func results(for query: String, count: Int) async throws -> [SearchResult]
}

/// Which backend `web search` uses, chosen in a fixed order with no other fallback: the selected model's provider search, else the person's search key, else none.
/// `gap` and `reason` say why the provider's own search is not used.
public enum SearchPath: Sendable {
    case provider(any SearchBackend)
    case key(any SearchBackend, gap: String)
    case unavailable(reason: String)
}

/// Why a search gave nothing. The text is what the model reads as the tool result, so each says what to do next.
public enum SearchFailure: Error, Equatable, LocalizedError {
    case unavailable(reason: String)
    case offline
    case rateLimited(service: String, seconds: Int)
    /// The service refused the request for a reason only the person can fix, such as a bad key or an empty balance.
    case refused(service: String, reason: String)
    case failed(service: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            "Web search is off. \(reason) Tell the user they can turn it on in Settings, Brain, Web search, by adding a Tavily API key or by choosing a model whose provider searches the web. Fetching a page whose address you already have still works."
        case .offline: "This Mac is offline, so web search cannot run."
        case .rateLimited(let service, let seconds): "\(service) is limiting searches. Try again in \(seconds) seconds."
        case .refused(let service, let reason): "\(service) refused the search: \(reason) Tell the user; Rick cannot fix this itself."
        case .failed(let service, let reason): "\(service) search failed: \(reason) Try again, or fetch a site you know."
        }
    }

    /// A 429, waiting what its Retry-After asked, or a minute when it named nothing.
    public static func limited(_ service: String, retryAfter: Duration?) -> SearchFailure {
        .rateLimited(service: service, seconds: max(1, Int((retryAfter ?? .seconds(60)).components.seconds)))
    }

    /// What an answer other than 2xx means. `message` is the service's own words, already free of the key. 432 and 433 are Tavily's plan and pay-as-you-go limits.
    public static func status(_ code: Int, service: String, retryAfter: Duration?, message: String) -> SearchFailure {
        let said = String(message.prefix(200))
        return switch code {
        case 429: limited(service, retryAfter: retryAfter)
        case 401, 403: .refused(service: service, reason: "the API key was not accepted. \(said)")
        case 402, 432, 433: .refused(service: service, reason: "the account is out of credit or over its plan limit. \(said)")
        default: .failed(service: service, reason: "HTTP \(code). \(said)")
        }
    }
}

/// Runs a search through the turn's `SearchPath`, keeps each answer for a while so paging and repeats cost nothing, and holds back calls to a service that asked to slow down.
public final class WebSearch: Sendable {
    static let pageSize = 10
    /// Results kept per search; later pages read from these, and the last page says where the cap fell.
    static let maxResults = 20
    /// Longest query sent; services refuse very long ones.
    static let queryCharacters = 400
    static let cacheLifetime: TimeInterval = 600
    static let cacheEntries = 64

    private struct Cached { var results: [SearchResult], expires: Date }
    private struct State {
        var cache: [String: Cached] = [:]
        var pausedUntil: [String: Date] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> Date
    /// The network state the model router keeps. A provider search checks it itself, since its server may be on this network.
    private let online: @Sendable () -> Bool

    public init(now: @escaping @Sendable () -> Date = { Date() }, online: @escaping @Sendable () -> Bool = { true }) { self.now = now; self.online = online }

    func search(_ rawQuery: String, page: Int, characters: Int = .max, path: SearchPath) async throws -> String {
        let backend: any SearchBackend
        switch path {
        case .provider(let chosen), .key(let chosen, _): backend = chosen
        case .unavailable(let reason): throw SearchFailure.unavailable(reason: reason)
        }
        let query = String(rawQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(Self.queryCharacters))
        let key = backend.name + "\n" + query.lowercased()
        if let hit = state.withLock({ $0.cache[key] }), hit.expires > now() { return Self.format(hit.results, provider: backend.name, page: page, characters: characters) }
        if let until = state.withLock({ $0.pausedUntil[backend.name] }), until > now() {
            throw SearchFailure.rateLimited(service: backend.name, seconds: max(1, Int(until.timeIntervalSince(now()).rounded(.up))))
        }
        if case .key = path, !online() { throw SearchFailure.offline }
        let results: [SearchResult]
        do { results = Self.unique(try await backend.results(for: query, count: Self.maxResults)) }
        catch let failure as SearchFailure {
            if case .rateLimited(let service, let seconds) = failure { state.withLock { $0.pausedUntil[service] = now().addingTimeInterval(TimeInterval(seconds)) } }
            throw failure
        }
        let kept = Array(results.prefix(Self.maxResults))
        remember(kept, as: key)
        return Self.format(kept, provider: backend.name, page: page, characters: characters)
    }

    private func remember(_ results: [SearchResult], as key: String) {
        state.withLock { state in
            let current = now()
            if state.cache.count >= Self.cacheEntries {
                state.cache = state.cache.filter { $0.value.expires > current }
                if state.cache.count >= Self.cacheEntries, let oldest = state.cache.min(by: { $0.value.expires < $1.value.expires })?.key { state.cache[oldest] = nil }
            }
            state.cache[key] = Cached(results: results, expires: current.addingTimeInterval(Self.cacheLifetime))
        }
    }

    /// Page `page` of `results`, numbered across pages. A small context shortens each entry; an address is never cut.
    static func format(_ results: [SearchResult], provider: String, page: Int, characters: Int = .max) -> String {
        let first = (page - 1) * pageSize
        let shown = results.dropFirst(first).prefix(pageSize)
        guard !shown.isEmpty else { return page > 1 ? "No more results for this search. Search again with other words." : "No results from \(provider). Try other words, or fetch a site you know." }
        let share = (characters - 120) / shown.count
        let body = shown.enumerated().map { index, r in
            let room = min(max(share - r.url.count - 12, 0), 1_000)
            let snippetLimit = min(160, room * 3 / 5)
            return "\(first + index + 1). \(Page.clip(r.title.isEmpty ? r.url : r.title, min(200, max(room * 2 / 5, 20))))\n   \(r.url)"
                + (r.snippet.isEmpty || snippetLimit < 20 ? "" : "\n   " + Page.clip(r.snippet, snippetLimit))
        }.joined(separator: "\n")
        let more = results.count > first + shown.count ? "\n[more: call again with page=\(page + 1)]"
            : results.count >= maxResults ? "\n[Rick keeps the first \(maxResults) results of a search. Search again with narrower words for others.]" : ""
        return "Results from \(provider), page \(page):\n" + body + more
    }

    /// Keeps the first of results that point at the same page (scheme, `www.`, fragment and trailing slash aside), and only http(s) links. O(n).
    static func unique(_ results: [SearchResult]) -> [SearchResult] {
        var seen = Set<String>()
        return results.filter { result in
            guard let scheme = URL(string: result.url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
            var identity = result.url.lowercased().replacing(/^https?:\/\/(www\.)?/, with: "")
            if let hash = identity.firstIndex(of: "#") { identity = String(identity[..<hash]) }
            while identity.hasSuffix("/") { identity.removeLast() }
            return seen.insert(identity).inserted
        }
    }
}
