import Foundation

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
