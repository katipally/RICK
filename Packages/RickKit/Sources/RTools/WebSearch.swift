import Foundation
import os
import RChat

struct SearchResult: Equatable { var title: String, url: String, snippet: String }

/// Why one provider gave nothing. The chain moves on to the next provider.
enum SearchFailure: Error {
    case blocked, unreadable, unreachable, busy

    var reason: String {
        switch self {
        case .blocked: "bot check"
        case .unreadable: "page format may have changed"
        case .unreachable: "no answer"
        case .busy: "too many searches queued"
        }
    }
}

struct SearchProvider: Sendable {
    typealias Parsed = (results: [SearchResult], token: String?)
    let name: String
    /// Least time between two requests to this provider.
    let gap: TimeInterval
    /// Pages after the first need the token the previous page handed out.
    let pagedByToken: Bool
    let request: @Sendable (_ query: String, _ page: Int, _ token: String?) -> URLRequest
    let parse: @Sendable (_ body: String) throws -> Parsed

    /// Keyless, no account, no self-hosting. Wikipedia is last because it only answers encyclopedic queries.
    static let chain = [duckDuckGo, duckDuckGoLite, wikipedia]
    static let userAgent = "Rick/1.0 (on-device macOS assistant)"
    static let duckDuckGo = form("DuckDuckGo", "https://html.duckduckgo.com/html/")
    static let duckDuckGoLite = form("DuckDuckGo Lite", "https://lite.duckduckgo.com/lite/")

    static let wikipedia = SearchProvider(name: "Wikipedia", gap: 0.3, pagedByToken: false, request: { query, page, _ in
        let fields = [("action", "query"), ("list", "search"), ("srsearch", query), ("srlimit", "10"), ("sroffset", "\((page - 1) * 10)"),
                      ("srprop", "snippet"), ("format", "json"), ("formatversion", "2"), ("utf8", "1")]
        var request = URLRequest(url: URL(string: "https://en.wikipedia.org/w/api.php?" + formEncoded(fields))!, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent") // Wikimedia rejects anonymous or generic agents
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }, parse: Wikipedia.parse)

    /// The two DuckDuckGo front ends share one request shape and one parser.
    private static func form(_ name: String, _ endpoint: String) -> SearchProvider {
        let url = URL(string: endpoint)!
        let origin = "https://" + url.host()!
        return SearchProvider(name: name, gap: 1.5, pagedByToken: true, request: { query, page, token in
            var fields = [("q", query), ("kl", "wt-wt")]
            if page == 1 { fields.append(("b", "")) }
            else {
                let offset = 10 + (page - 2) * 15
                fields += [("s", "\(offset)"), ("dc", "\(offset + 1)"), ("nextParams", ""), ("v", "l"), ("o", "json"), ("api", "d.js"), ("vqd", token ?? "")]
            }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.httpBody = Data(formEncoded(fields).utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            // The form post the page's own search box sends, as ddgs and SearXNG send it. Lite answered a plain GET with a bot check.
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.setValue(origin + "/", forHTTPHeaderField: "Referer")
            return request
        }, parse: DuckDuckGo.parse)
    }

    /// Strict form encoding: `+` and `&` inside a query must not survive as separators.
    static func formEncoded(_ fields: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
    }
}

/// DuckDuckGo first, then its lighter page, then Wikipedia. One answer per call.
/// A provider that shows a bot check or a page nobody can read is skipped for a while, longer each time it happens again.
public final class WebSearch: Sendable {
    static let resultLimit = 10
    static let cacheLifetime: TimeInterval = 600
    static let cacheEntries = 64
    static let firstPause: TimeInterval = 300
    static let longestPause: TimeInterval = 3600
    static let attempts = 2
    /// A call that would wait longer than this for its slot skips the provider instead.
    static let longestWait: TimeInterval = 5

    private struct Cached { var text: String, expires: Date }
    private struct State {
        var cache: [String: Cached] = [:]
        var tokens: [String: String] = [:]
        var strikes: [String: Int] = [:]
        var pausedUntil: [String: Date] = [:]
        var nextSlot: [String: Date] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(now: @escaping @Sendable () -> Date = { Date() }, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    func search(_ rawQuery: String, page: Int, characters: Int = .max, using fetcher: any Fetching) async throws -> String {
        // DuckDuckGo refuses very long queries.
        let query = String(rawQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(400))
        let cacheKey = "\(query.lowercased())\n\(page)\n\(characters)"
        if let hit = state.withLock({ $0.cache[cacheKey] }), hit.expires > now() { return hit.text }
        var problems: [String] = [], sawEmpty = false
        for provider in SearchProvider.chain {
            if state.withLock({ ($0.pausedUntil[provider.name] ?? .distantPast) > now() }) { problems.append("\(provider.name): paused after a failure"); continue }
            do {
                let results = try await results(from: provider, query: query, page: page, fetcher: fetcher)
                guard !results.isEmpty else { sawEmpty = true; continue }
                let text = Self.format(results, provider: provider.name, page: page, characters: characters)
                remember(text, as: cacheKey)
                return text
            } catch let failure as SearchFailure {
                problems.append("\(provider.name): \(failure.reason)")
            } catch is HostUnreachableError {
                problems.append("\(provider.name): connection failed")
            }
        }
        if sawEmpty { return page > 1 ? "No more results." : "No results." }
        throw ChatError.unavailable("Search failed (\(problems.joined(separator: "; "))). Try again in a few minutes, or fetch a specific site.")
    }

    private func results(from provider: SearchProvider, query: String, page: Int, fetcher: any Fetching) async throws -> [SearchResult] {
        // A token is only good for the provider and the exact query that handed it out.
        let key = provider.name + "\n" + query
        var token: String?
        if provider.pagedByToken && page > 1 {
            token = state.withLock { $0.tokens[key] }
            if token == nil { token = try await attempt(provider, query: query, key: key, page: 1, token: nil, fetcher: fetcher).token }
            guard token != nil else { throw SearchFailure.unreadable }
        }
        return Self.unique(try await attempt(provider, query: query, key: key, page: page, token: token, fetcher: fetcher).results)
    }

    /// One request, retried once after a timeout or dropped connection.
    private func attempt(_ provider: SearchProvider, query: String, key: String, page: Int, token: String?, fetcher: any Fetching) async throws -> SearchProvider.Parsed {
        for tryNumber in 1... {
            try await throttle(provider)
            do {
                let fetched = try await fetcher.fetch(provider.request(query, page, token), maxBytes: 400_000)
                switch fetched.status {
                case 202, 403, 418, 429: pause(provider); throw SearchFailure.blocked
                case 200..<300: break
                case 500...599: throw TransientFetchError("HTTP \(fetched.status)")
                default: throw SearchFailure.unreachable
                }
                let parsed: SearchProvider.Parsed
                do { parsed = try provider.parse(WebTool.decode(fetched.data, contentType: fetched.contentType)) }
                catch let failure as SearchFailure { pause(provider); throw failure }
                state.withLock { state in
                    state.strikes[provider.name] = nil
                    if let token = parsed.token {
                        if state.tokens.count >= Self.cacheEntries { state.tokens = [:] }
                        state.tokens[key] = token
                    }
                }
                return parsed
            } catch is TransientFetchError {
                guard tryNumber < Self.attempts else { throw SearchFailure.unreachable }
                try await sleep(.milliseconds(Int.random(in: 300...900)))
            }
        }
        throw SearchFailure.unreachable
    }

    /// Claims the next free slot for the provider, so concurrent or rapid calls queue instead of piling on.
    /// The queue stays short: a call that would wait past `longestWait` fails fast, and a cancelled wait hands its slot back.
    private func throttle(_ provider: SearchProvider) async throws {
        let (slot, wait) = try state.withLock { state -> (Date, TimeInterval) in
            let current = now()
            let slot = max(state.nextSlot[provider.name] ?? current, current)
            guard slot.timeIntervalSince(current) <= Self.longestWait else { throw SearchFailure.busy }
            state.nextSlot[provider.name] = slot.addingTimeInterval(provider.gap)
            return (slot, slot.timeIntervalSince(current))
        }
        guard wait > 0 else { return }
        do { try await sleep(.seconds(wait)) } catch {
            state.withLock { if $0.nextSlot[provider.name] == slot.addingTimeInterval(provider.gap) { $0.nextSlot[provider.name] = slot } }
            throw error
        }
    }

    private func pause(_ provider: SearchProvider) {
        state.withLock { state in
            // Calls already in flight when the first one hit the wall are one strike, not several.
            guard (state.pausedUntil[provider.name] ?? .distantPast) <= now() else { return }
            let strikes = (state.strikes[provider.name] ?? 0) + 1
            state.strikes[provider.name] = strikes
            state.pausedUntil[provider.name] = now().addingTimeInterval(min(Self.firstPause * pow(2, Double(strikes - 1)), Self.longestPause))
        }
    }

    private func remember(_ text: String, as key: String) {
        state.withLock { state in
            let current = now()
            if state.cache.count >= Self.cacheEntries {
                state.cache = state.cache.filter { $0.value.expires > current }
                if state.cache.count >= Self.cacheEntries, let oldest = state.cache.min(by: { $0.value.expires < $1.value.expires })?.key { state.cache[oldest] = nil }
            }
            state.cache[key] = Cached(text: text, expires: current.addingTimeInterval(Self.cacheLifetime))
        }
    }

    /// Pages are numbered, so no result may be dropped for the next page to follow on; a small context shortens each one.
    static func format(_ results: [SearchResult], provider: String, page: Int, characters: Int = .max) -> String {
        let first = (page - 1) * resultLimit
        let shown = results.prefix(resultLimit)
        let share = (characters - 120) / max(shown.count, 1)
        let body = shown.enumerated().map { index, r in
            let room = min(max(share - r.url.count - 12, 0), 1_000)
            let snippetLimit = min(160, room * 3 / 5)
            return "\(first + index + 1). \(Page.clip(r.title, min(200, max(room * 2 / 5, 20))))\n   \(r.url)"
                + (r.snippet.isEmpty || snippetLimit < 20 ? "" : "\n   " + Page.clip(r.snippet, snippetLimit))
        }.joined(separator: "\n")
        return "Results from \(provider), page \(page):\n" + body + (results.count >= 5 ? "\n[more: call again with page=\(page + 1)]" : "")
    }

    /// Keeps the first of results that point at the same page (scheme, `www.`, fragment and trailing slash aside).
    static func unique(_ results: [SearchResult]) -> [SearchResult] {
        var seen = Set<String>()
        return results.filter { result in
            var identity = result.url.lowercased().replacing(/^https?:\/\/(www\.)?/, with: "")
            if let hash = identity.firstIndex(of: "#") { identity = String(identity[..<hash]) }
            while identity.hasSuffix("/") { identity.removeLast() }
            return seen.insert(identity).inserted
        }
    }
}

enum DuckDuckGo {
    static let maxResults = 50
    /// Longest stretch searched for a closing tag, so unclosed markup costs a window per result, not a page.
    static let window = 3000

    /// Reads both front ends. Only the result classes matter, so layout changes around them do not break it.
    /// Linear in the page: a tag cannot span another `<`, and each result reads at most `window` characters.
    static func parse(_ html: String) throws -> SearchProvider.Parsed {
        let tags = html.matches(of: /<(a|div|td|span|h2)\b[^<>]*\b(result__a|result__snippet|result-link|result-snippet)\b[^<>]*>/.ignoresCase())
        var results: [SearchResult] = []
        var open: Int?
        for tag in tags {
            let isLink = tag.1.lowercased() == "a" && ["result__a", "result-link"].contains(tag.2.lowercased())
            if isLink {
                open = nil
                if results.count >= maxResults { break }
                guard let link = href(in: String(tag.0)), let url = target(link) else { continue }
                let title = HTMLText.inline(inner(html, after: tag.1, tag.range))
                guard !title.isEmpty else { continue }
                results.append(SearchResult(title: title, url: url, snippet: ""))
                open = results.count - 1
            } else if let index = open, results[index].snippet.isEmpty {
                results[index].snippet = HTMLText.inline(inner(html, after: tag.1, tag.range))
            }
        }
        if results.isEmpty {
            if html.contains("anomaly-modal") || html.contains("challenge-form") { throw SearchFailure.blocked }
            if !html.contains("no-results") { throw SearchFailure.unreadable }
        }
        let token = html.firstMatch(of: /name=["']vqd["'][^>]*?value=["']([^"']+)["']/).map { String($0.1) }
        return (results, token)
    }

    private static func inner(_ html: String, after name: Substring, _ range: Range<String.Index>) -> String {
        let rest = html[range.upperBound...].prefix(window)
        guard let close = rest.range(of: "</\(name.lowercased())>", options: .caseInsensitive) else { return String(rest.prefix(400)) }
        return String(rest[..<close.lowerBound])
    }

    private static func href(in tag: String) -> String? {
        guard let match = tag.firstMatch(of: /\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')/.ignoresCase()),
              let value = match.1 ?? match.2 else { return nil }
        return HTMLText.decode(String(value))
    }

    /// Unwraps DuckDuckGo's redirect link; drops ads and anything that is not http(s).
    private static func target(_ href: String) -> String? {
        var link = href.hasPrefix("//") ? "https:" + href : href
        if let wrapped = URLComponents(string: link)?.queryItems?.first(where: { $0.name == "uddg" })?.value { link = wrapped }
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()),
              !(url.host() ?? "").hasSuffix("duckduckgo.com") else { return nil }
        return url.absoluteString
    }
}

enum Wikipedia {
    private struct Reply: Decodable {
        struct Hit: Decodable { var title: String, snippet: String }
        struct Query: Decodable { var search: [Hit] }
        var query: Query?
    }

    static func parse(_ json: String) throws -> SearchProvider.Parsed {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(json.utf8)), let hits = reply.query?.search else { throw SearchFailure.unreadable }
        return (hits.map { hit in
            let path = hit.title.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            return SearchResult(title: hit.title, url: "https://en.wikipedia.org/wiki/" + path, snippet: HTMLText.inline(hit.snippet))
        }, nil)
    }
}
