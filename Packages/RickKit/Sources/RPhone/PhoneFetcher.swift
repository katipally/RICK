import Foundation
import RChat
import RToolsCore
import os

/// The phone's `Fetching`, and the one `URLSession` of the process: the model clients and web fetches share it, so streaming requests and page loads reuse connections and the radio stays up once.
public struct PhoneFetcher: Fetching {
    /// Suited to streaming: it waits for a connection instead of failing, and keeps no cookies or cache, so a page fetch never carries the person's identity.
    public static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 60
        configuration.allowsConstrainedNetworkAccess = true
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static let pageTimeout: TimeInterval = 15

    /// Judges each redirect to a new site, as `LiveFetcher` does, and gives up at once when the phone is offline instead of waiting for a connection.
    private final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        let origin: String
        private let stopped = OSAllocatedUnfairLock<String?>(initialState: nil)
        private let offline = OSAllocatedUnfairLock(initialState: false)
        var reason: String? { stopped.withLock { $0 } }
        var wasOffline: Bool { offline.withLock { $0 } }

        init(origin: String) { self.origin = origin }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, WebGuard.allows(url), await WebGuard.resolvesPublic(url) else { return nil }
            if let host = url.host(percentEncoded: false)?.lowercased(), !LiveFetcher.sameSite(host, origin), let judge = LiveFetcher.judgeRedirect, let reason = await judge(host) {
                stopped.withLock { $0 = reason }
                return nil
            }
            return request
        }

        func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
            offline.withLock { $0 = true }
            task.cancel()
        }
    }

    private let session: URLSession

    public init(session: URLSession = PhoneFetcher.session) { self.session = session }

    public func fetch(_ request: URLRequest, maxBytes: Int) async throws -> FetchedPage {
        guard let url = request.url, await WebGuard.resolvesPublic(url) else { throw ChatError.invalidRequest("That address is not on the public web.") }
        var request = request
        request.timeoutInterval = Self.pageTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        for (field, value) in [("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"),
                               ("Accept", "text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.1"), ("Accept-Language", "en-US,en;q=0.9")] where request.value(forHTTPHeaderField: field) == nil {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let redirects = Redirects(origin: url.host(percentEncoded: false)?.lowercased() ?? "")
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
            case .cancelled: throw redirects.wasOffline ? ChatError.unavailable("No internet connection.") : CancellationError()
            default: throw HostUnreachableError("Could not load the page: \(error.localizedDescription)")
            }
        }
    }
}
