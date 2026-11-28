import Foundation
import Observation
import RHome
import WebKit

public struct WebKitOptions: Sendable {
    /// The persistent profile "Rick": one data store shared by every tab and every launch.
    public static let profileID = UUID(uuidString: "5B1D7E0A-3C44-4E0B-9F5A-52C1A8F0E9D1")!

    /// A throwaway data store: nothing is kept after the session, and no cookie backup is written or read.
    public var isPrivate = false
    /// Replaces the default user agent, which is the system's own with Safari's version tokens added so sites treat the view as Safari.
    public var userAgent: String?
    /// iOS only: asks pages for their desktop layout. macOS pages are always desktop.
    public var desktopMode = false
    public var maxTabs = 6
    /// A tab other than the current one that nobody used for this long is closed.
    public var idleTabLimit: Duration = .seconds(600)
    /// Where downloads land. Nil refuses downloads, as the Chromium route does.
    public var downloads: URL?
    /// Where the cookie backup file lives. Nil turns the backup off.
    public var cookieBackup: URL?
    /// The one backup file, in Rick's home, that the browser, the imports and sync all name, so an imported cookie the web view loses is put back from the same file.
    public static func cookieBackup(in home: RickHome) -> URL { home.browser.appendingPathComponent("webkit-cookies.json") }
    /// The first size of each tab's view; a host that shows the view resizes it.
    public var viewport: CGSize

    public init() {
        #if os(iOS)
        viewport = CGSize(width: 390, height: 844)
        #else
        viewport = CGSize(width: 1280, height: 800)
        #endif
    }
}

/// Who holds the page: the user, who took it over, or the host, which cannot run it in the background.
public enum WebKitPause: Sendable, Equatable { case user, background }

public enum WebKitError: Error, LocalizedError, Equatable, Sendable {
    /// A page script did not answer within `seconds`.
    case timedOut(seconds: Int)
    /// The page is held; nothing the model does reaches it until `resume`.
    case paused(WebKitPause)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds): "The page did not answer in \(seconds) seconds. Read the page again, or use open to load it again."
        case .paused(.user): "The user has taken over the browser. Wait until they hand it back."
        case .paused(.background): "The app is in the background, which stops its browser. Browsing resumes when the user returns to the app. Finish what you can without the browser, or say it is waiting."
        }
    }
}

/// What a SwiftUI host shows: the current tab's view, the agent's pointer, and whether the user must act.
@MainActor @Observable
public final class WebKitPresence {
    public internal(set) var webView: WKWebView?
    /// Where the agent last pointed, in the current view's own coordinates; nil when it has not pointed on this page.
    public internal(set) var cursor: CGPoint?
    public internal(set) var pausedBy: WebKitPause?
    public var isPaused: Bool { pausedBy != nil }
    /// "password", "payment" or "passkey" while the current page needs the user's own hands.
    public internal(set) var handoff: String?
    public internal(set) var tabCount = 0
}

/// Cookies kept apart from the web view's own store, because Safari's tracking prevention deletes script-set and idle-site cookies.
/// Saved per domain, restored at session start for any the store lost. Not encrypted on macOS: the file is owner-only and excluded from backups;
/// on iOS it is also under complete data protection.
struct CookieBackup: Sendable {
    static let perDomainLimit = 100
    static let totalLimit = 1000

    struct Entry: Codable, Sendable {
        var name: String, value: String, domain: String, path: String
        var expires: Date?
        var secure: Bool, httpOnly: Bool
        var sameSite: String?

        init(_ cookie: HTTPCookie) {
            name = cookie.name; value = cookie.value; domain = cookie.domain; path = cookie.path
            expires = cookie.expiresDate; secure = cookie.isSecure; httpOnly = cookie.isHTTPOnly; sameSite = cookie.sameSitePolicy?.rawValue
        }

        var key: String { "\(name)|\(domain)|\(path)" }
        var isExpired: Bool { expires.map { $0 < .now } ?? false }

        var cookie: HTTPCookie? {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
            if let expires { properties[.expires] = expires }
            if secure { properties[.secure] = "TRUE" }
            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite { properties[.sameSitePolicy] = sameSite }
            return HTTPCookie(properties: properties)
        }
    }

    let file: URL

    func load() -> [Entry] {
        guard let data = try? Data(contentsOf: file), let byDomain = try? JSONDecoder().decode([String: [Entry]].self, from: data) else { return [] }
        return byDomain.values.flatMap { $0 }.filter { !$0.isExpired }
    }

    /// Keeps the live cookies, the longest-lived first within each domain and overall: O(n log n) in the cookie count.
    func save(_ live: [Entry]) {
        let byDomain = Dictionary(grouping: live.filter { !$0.isExpired }, by: \.domain).mapValues {
            Array($0.sorted { ($0.expires ?? .distantFuture) > ($1.expires ?? .distantFuture) }.prefix(Self.perDomainLimit))
        }
        var kept: [String: [Entry]] = [:], total = 0
        for domain in byDomain.keys.sorted() {
            guard let entries = byDomain[domain], total + entries.count <= Self.totalLimit else { continue }
            kept[domain] = entries; total += entries.count
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(kept)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: file, options: .atomic)
            #endif
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            var excluded = URLResourceValues(), target = file
            excluded.isExcludedFromBackup = true
            try target.setResourceValues(excluded)
        } catch {
            RickLog.error("Could not save the browser cookie backup: \(error.localizedDescription)")
        }
    }
}
