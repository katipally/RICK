import Foundation
import Observation
import RStore

/// What the Browser data section of Settings shows and does, on the Mac and the iPhone: what was imported, the imports themselves and removal. The vault count and the table counts
/// are read, never the logins themselves. Everything that blocks (the Keychain, SQLite, a ZIP) runs off the main actor.
@MainActor @Observable
public final class BrowserDataModel {
    public private(set) var counts = BrowserDataCounts()
    /// Saved logins in the Keychain vault. Passwords are never held here.
    public private(set) var logins = 0
    /// What is running now, for a row's progress text.
    public private(set) var working: String?
    public private(set) var summary: BrowserImportSummary?
    public private(set) var problem: String?
    /// Set when a Safari read on the Mac was refused, so the screen can point at Full Disk Access and the export.
    public private(set) var needsFullDiskAccess = false

    @ObservationIgnored private let store: BrowserDataStore
    @ObservationIgnored private let vault: BrowserVault
    @ObservationIgnored private let cookieBackup: URL?

    /// `cookieBackup` is the file the browser's `WebKitOptions.cookieBackup` names; with another file, an imported cookie the web view later loses is not restored.
    public init(store: BrowserDataStore, vault: BrowserVault = BrowserVault(), cookieBackup: URL?) {
        self.store = store
        self.vault = vault
        self.cookieBackup = cookieBackup
    }

    /// Follows the tables until the caller's task ends, so what a sync brings in shows at once. Event driven; no timer.
    public func watch() async {
        await refresh()
        for await _ in store.changes() { await refresh() }
    }

    public func refresh() async {
        let vault = vault
        counts = (try? await store.counts()) ?? counts
        logins = (try? await Task.detached { try vault.logins().count }.value) ?? logins
    }

    // MARK: Imports

    /// Safari's "Export Browsing Data" ZIP, from either platform. The ZIP is read in memory and deleted afterwards, since it holds saved passwords in plain text.
    public func importSafariExport(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        await run("Safari export", read: { try SafariExport.read(zip: url) }, source: "Safari")
        guard problem == nil else { return }
        do { try FileManager.default.removeItem(at: url) } catch { summary?.notes.append("Rick could not delete the exported ZIP. Delete it yourself: it holds your passwords as plain text.") }
    }

    #if os(macOS)
    public var chromiumBrowsers: [ChromiumFamily] { ChromiumFamily.installed() }

    /// macOS asks the person to let Rick read the browser's Safe Storage key, which unlocks its cookies and passwords.
    public func importChromium(_ family: ChromiumFamily) async {
        await run(family.name, read: { try ChromiumImport.read(family) }, source: family.name)
    }

    /// Bookmarks and history straight from Safari, which needs Full Disk Access.
    public func importSafariOnThisMac() async {
        await run("Safari", read: { try SafariLocal.read() }, source: "Safari")
    }
    #endif

    private func run(_ name: String, read: @escaping @Sendable () throws -> BrowserImportBatch, source: String) async {
        guard working == nil else { return }
        working = name
        (problem, summary, needsFullDiskAccess) = (nil, nil, false)
        defer { working = nil }
        do {
            let batch = try await Self.read(read)
            summary = await batch.commit(into: store, vault: vault, backup: cookieBackup, source: source)
        } catch {
            problem = error.localizedDescription
            if let known = error as? BrowserImportError, case .needsFullDiskAccess = known { needsFullDiskAccess = true }
        }
        await refresh()
    }

    @concurrent private static func read(_ work: @Sendable () throws -> BrowserImportBatch) async throws -> BrowserImportBatch { try work() }

    // MARK: Removal

    /// Deletes the imported bookmarks, history and cookies (from this device's web view too) and every login in the vault. Synced rows and the iCloud Keychain items go from the other device as well.
    public func removeAll() async {
        guard working == nil else { return }
        working = "Removing"
        (problem, summary) = (nil, nil)
        defer { working = nil }
        let vault = vault
        do {
            let blobs = try await store.cookieSets().map(\.cookies)
            await BrowserCookies.remove(BrowserCookies.decode(blobs), backup: cookieBackup)
            try await store.clear()
            _ = try await Task.detached { try vault.removeAll() }.value
        } catch { problem = error.localizedDescription }
        await refresh()
    }

    // MARK: Sync hooks

    /// For `CookieHooks` on the app that builds the sync codecs: cookies that arrived from another device go into this one's web view, and ones deleted elsewhere come out.
    public static func installCookies(_ blobs: [Data], backup: URL?) async { await BrowserCookies.install(BrowserCookies.decode(blobs), backup: backup) }
    public static func removeCookies(_ blobs: [Data], backup: URL?) async { await BrowserCookies.remove(BrowserCookies.decode(blobs), backup: backup) }
}
