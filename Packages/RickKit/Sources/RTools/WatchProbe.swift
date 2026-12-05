import CryptoKit
import Foundation
import RHome
import RStore
import RToolsCore

/// What a watch reads in code before a model runs: a fingerprint of a page's readable text or of a file. Nothing here asks the person or calls a model.
public struct WatchProbe: Sendable {
    public enum Reading: Equatable, Sendable {
        case state(String)
        /// The source cannot be read now, with the reason. The watch stays quiet and keeps its last state.
        case unavailable(String)
    }

    let fetcher: any Fetching

    public init(fetcher: any Fetching = LiveFetcher()) { self.fetcher = fetcher }

    /// The check's reading, nil for a watch with none, which always runs. O(page size).
    public func read(_ check: WatchCheck) async -> Reading? {
        switch check {
        case .none: return nil
        case .file(let path): return .state(FileFingerprint.of(path))
        case .page(let url):
            guard WebGuard.allows(url) else { return .unavailable("The address is not a public web page.") }
            do {
                let page = try await LiveFetcher.$judgeRedirect.withValue({ "It moved to \($0), a site the watch was not approved for." }) { try await fetcher.fetch(url, maxBytes: WebTool.pageBytes) }
                guard page.status < 300 else { return .unavailable("The site answered HTTP \(page.status).") }
                let raw = WebTool.decode(page.data, contentType: page.contentType), type = page.contentType.lowercased()
                let readable = type.contains("html") || type.isEmpty ? HTMLText.plain(raw).text : raw
                return .state(Self.fingerprint(readable))
            } catch is CancellationError { return .unavailable("The check was stopped.") } catch { return .unavailable(error.localizedDescription) }
        }
    }

    /// SHA-256 of `text` with its whitespace runs made single spaces, so a page that only reflowed reads the same.
    public static func fingerprint(_ text: String) -> String {
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
