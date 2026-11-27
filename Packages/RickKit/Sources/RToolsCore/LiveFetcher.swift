import Foundation
import RChat
import os

/// Ephemeral, cookie-free, cache-free, and answers nothing that identifies the user or Mac.
public struct LiveFetcher: Fetching {
    /// Set around a fetch to judge each redirect to a new site: nil lets it through, a reason stops it and is thrown to the caller.
    @TaskLocal package static var judgeRedirect: (@Sendable (String) async -> String?)?

    private final class Guard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let origin: String
        let judge: (@Sendable (String) async -> String?)?
        private let stopped = OSAllocatedUnfairLock<String?>(initialState: nil)
        var reason: String? { stopped.withLock { $0 } }

        init(origin: String, judge: (@Sendable (String) async -> String?)?) { self.origin = origin; self.judge = judge }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, WebGuard.allows(url), await WebGuard.resolvesPublic(url) else { return nil }
            if let host = url.host(percentEncoded: false)?.lowercased(), !LiveFetcher.sameSite(host, origin), let judge, let reason = await judge(host) {
                stopped.withLock { $0 = reason }
                return nil
            }
            return request
        }

    }

    /// The same host, or the same host with or without `www.`.
    package static func sameSite(_ a: String, _ b: String) -> Bool { a.trimmingPrefix("www.") == b.trimmingPrefix("www.") }

    package static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            "Accept": "text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.1",
            "Accept-Language": "en-US,en;q=0.9"
        ]
        return configuration
    }

    public init() {}

    public func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage {
        guard let url = request.url, await WebGuard.resolvesPublic(url) else { throw ChatError.invalidRequest("That address is not on the public web.") }
        let session = URLSession(configuration: Self.configuration())
        defer { session.finishTasksAndInvalidate() }
        let redirects = Guard(origin: url.host(percentEncoded: false)?.lowercased() ?? "", judge: Self.judgeRedirect)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            if let reason = redirects.reason { throw ChatError.invalidRequest("The site redirected. " + reason) }
            var data = Data(), truncated = false
            for try await byte in bytes {
                if data.count >= maxBytes { truncated = true; break }
                data.append(byte)
            }
            let http = response as? HTTPURLResponse
            return FetchedPage(status: http?.statusCode ?? 200, contentType: http?.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType ?? "", data: data, truncated: truncated, retryAfter: HTTPFailure.retryAfter(in: http))
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .dataNotAllowed: throw ChatError.unavailable("No internet connection.")
            case .timedOut: throw TransientFetchError("The site took too long to answer.")
            case .networkConnectionLost, .cannotConnectToHost: throw TransientFetchError("The connection dropped.")
            case .cancelled: throw CancellationError()
            default: throw HostUnreachableError("Could not load the page: \(error.localizedDescription)")
            }
        }
    }
}
