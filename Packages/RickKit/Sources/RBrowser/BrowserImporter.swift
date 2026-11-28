import Foundation
import RHome
import RStore
import WebKit

public struct BrowserImportSummary: Sendable, Equatable {
    public var bookmarks = 0, history = 0, cookies = 0, credentials = 0
    /// Logins the vault does not keep: not https, or no password.
    public var skippedCredentials = 0
    /// What was left out or could not be done, in words for the person.
    public var notes: [String] = []
}

/// Cookies in Rick's WebKit profile. The persistent store is found by its identifier, so these calls reach the same cookies as every `WebKitBrowser` tab, and the backup file is the one
/// `WebKitOptions.cookieBackup` names, so a cookie the store later loses is put back and a removed one is not.
@MainActor
enum BrowserCookies {
    static func install(_ entries: [CookieBackup.Entry], backup: URL?) async {
        let store = WKWebsiteDataStore(forIdentifier: WebKitOptions.profileID).httpCookieStore
        for cookie in entries.compactMap(\.cookie) { await store.setCookie(cookie) }
        guard let backup = backup.map({ CookieBackup(file: $0) }) else { return }
        var merged = Dictionary(backup.load().map { ($0.key, $0) }, uniquingKeysWith: { _, new in new })
        for entry in entries { merged[entry.key] = entry }
        backup.save(Array(merged.values))
    }

    static func remove(_ entries: [CookieBackup.Entry], backup: URL?) async {
        let store = WKWebsiteDataStore(forIdentifier: WebKitOptions.profileID).httpCookieStore
        for cookie in entries.compactMap(\.cookie) { await store.deleteCookie(cookie) }
        guard let backup = backup.map({ CookieBackup(file: $0) }) else { return }
        let gone = Set(entries.map(\.key))
        backup.save(backup.load().filter { !gone.contains($0.key) })
    }

    nonisolated static func decode(_ blobs: [Data]) -> [CookieBackup.Entry] {
        blobs.flatMap { (try? JSONDecoder().decode([CookieBackup.Entry].self, from: $0)) ?? [] }
    }

    /// One set per domain, the longest-lived cookies first, within the same per-domain and total limits the backup keeps. O(n log n).
    nonisolated static func sets(from entries: [CookieBackup.Entry], source: String) -> [CookieSetItem] {
        let byDomain = Dictionary(grouping: entries.filter { !$0.isExpired }, by: \.domain)
        var kept: [CookieSetItem] = [], total = 0
        for domain in byDomain.keys.sorted() {
            let cookies = Array((byDomain[domain] ?? []).sorted { ($0.expires ?? .distantFuture) > ($1.expires ?? .distantFuture) }.prefix(CookieBackup.perDomainLimit))
            guard total + cookies.count <= CookieBackup.totalLimit, let blob = try? JSONEncoder().encode(cookies) else { continue }
            kept.append(CookieSetItem(domain: domain, cookies: blob, count: cookies.count, source: source))
            total += cookies.count
        }
        return kept
    }
}

extension BrowserImportBatch {
    /// Stores bookmarks, history and cookie sets, puts the cookies into the web view's store, and hands the logins to the Keychain. A part that fails is named in `notes` and does not stop the others.
    /// The credentials are in this value only until the vault has them.
    func commit(into store: BrowserDataStore, vault: BrowserVault, backup: URL?, source: String) async -> BrowserImportSummary {
        var summary = BrowserImportSummary(skippedCredentials: skippedCredentials, notes: notes)
        do {
            try await store.addBookmarks(bookmarks)
            summary.bookmarks = bookmarks.count
            try await store.addHistory(history)
            summary.history = history.count
        } catch { summary.notes.append("Bookmarks and history could not be saved: \(error.localizedDescription)") }
        if !cookies.isEmpty {
            let sets = BrowserCookies.sets(from: cookies, source: source)
            do {
                try await store.setCookieSets(sets)
                await BrowserCookies.install(BrowserCookies.decode(sets.map(\.cookies)), backup: backup)
                summary.cookies = sets.reduce(0) { $0 + $1.count }
            } catch { summary.notes.append("Cookies could not be saved: \(error.localizedDescription)") }
        }
        if !credentials.isEmpty {
            let credentials = credentials
            do { summary.credentials = try await Task.detached { try vault.save(credentials) }.value } catch { summary.notes.append("Passwords could not be saved to the Keychain: \(error.localizedDescription)") }
        }
        return summary
    }
}
