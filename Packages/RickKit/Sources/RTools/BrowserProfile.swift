import Foundation
import RChat
import SQLite3

/// A stable Chromium-family browser found on this Mac.
struct BrowserInstall: Equatable, Sendable {
    var name: String
    var executable: URL
    /// The browser's own profile folder under Application Support, the source of the real-profile copy.
    var support: String
}

enum BrowserLocator {
    /// In preference order. Beta, Dev and Canary are other apps with other bundle ids and are never matched.
    private static let known: [(app: String, id: String, support: String)] = [
        ("Google Chrome", "com.google.Chrome", "Google/Chrome"),
        ("Microsoft Edge", "com.microsoft.edgemac", "Microsoft Edge"),
        ("Brave Browser", "com.brave.Browser", "BraveSoftware/Brave-Browser"),
        ("Chromium", "org.chromium.Chromium", "Chromium")
    ]
    static let defaultFolders = [URL(filePath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")]

    /// Every supported browser installed in `folders`, in preference order.
    static func installed(in folders: [URL] = defaultFolders) -> [BrowserInstall] {
        known.compactMap { browser in
            folders.lazy.compactMap { folder -> BrowserInstall? in
                let bundle = folder.appending(path: browser.app + ".app")
                guard let info = NSDictionary(contentsOf: bundle.appending(path: "Contents/Info.plist")),
                      info["CFBundleIdentifier"] as? String == browser.id, let executable = info["CFBundleExecutable"] as? String else { return nil }
                let url = bundle.appending(path: "Contents/MacOS/" + executable)
                return FileManager.default.isExecutableFile(atPath: url.path) ? BrowserInstall(name: browser.app, executable: url, support: browser.support) : nil
            }.first
        }
    }

    /// The first installed browser the user agreed to, else the first installed.
    static func find(in folders: [URL] = defaultFolders, preferring agreed: (String) -> Bool = { _ in false }) -> BrowserInstall? {
        let found = installed(in: folders)
        return found.first { agreed($0.name) } ?? found.first
    }

    /// The Chrome for Testing Rick downloaded into `root/chromium`. It starts with no logins, so it has no profile to copy.
    static func downloaded(in root: URL) -> BrowserInstall? {
        let executable = root.appending(path: "chromium/\(ChromeForTesting.appName).app/Contents/MacOS/\(ChromeForTesting.appName)")
        return FileManager.default.isExecutableFile(atPath: executable.path) ? BrowserInstall(name: ChromeForTesting.displayName, executable: executable, support: "") : nil
    }

    static let missing = ChatError.unavailable("No supported browser is installed. Ask the user to install Google Chrome from google.com/chrome, then try again.")
}

enum RealProfileError: Error, LocalizedError, Equatable {
    case missing(String), locked(String), unreadable(String), notRemoved(String)
    var errorDescription: String? {
        switch self {
        case .missing(let browser): "No \(browser) profile was found to copy logins from."
        case .locked(let browser): "\(browser) is open and holds its login files locked, and there is no earlier copy. Ask the user to quit \(browser) once, then try again."
        case .unreadable(let detail): "The login files could not be copied (\(detail))."
        case .notRemoved(let detail): "The copy of the user's browser logins could not be deleted (\(detail)). Ask the user to delete the folder ~/.rick/browser/real."
        }
    }
}

/// The only place browser credentials are copied or removed. Everything it writes is owner-only, kept out of backups, and never logged.
enum RealProfileCopy {
    /// Relative to a profile folder. Caches, extensions, service workers, history, autofill cards and addresses, account tokens and site permission grants stay behind.
    static let authFiles = ["Network/Cookies", "Cookies", "Login Data"]
    /// Once copied by earlier versions; removed from an existing copy.
    static let retired = ["Web Data", "Preferences"]
    static let marker = ".rick-copy-complete"

    /// Brings `destination` up to date with the last-used profile in `userData`. Returns a note for the model when an older copy was reused.
    static func refresh(from userData: URL, browser: String, into destination: URL) throws -> String? {
        let fm = FileManager.default
        let source = userData.appending(path: lastUsedProfile(in: userData))
        guard fm.fileExists(atPath: source.path) else { throw RealProfileError.missing(browser) }
        try secureFolder(destination)
        let target = destination.appending(path: "Default")
        try secureFolder(target)
        for file in retired { try? fm.removeItem(at: target.appending(path: file)) }
        var staged: [(temporary: URL, final: URL)] = []
        defer { for file in staged { try? fm.removeItem(at: file.temporary) } }
        var locked = false
        for file in authFiles {
            let from = source.appending(path: file), final = target.appending(path: file)
            guard fm.fileExists(atPath: from.path) else { continue }
            try secureFolder(final.deletingLastPathComponent())
            let temporary = final.appendingPathExtension("rick-tmp")
            try? fm.removeItem(at: temporary)
            do {
                try backup(from, to: temporary)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
                staged.append((temporary, final))
            } catch {
                try? fm.removeItem(at: temporary)
                guard case RealProfileError.locked? = error as? RealProfileError else { throw error }
                locked = true
            }
        }
        let markerURL = destination.appending(path: marker)
        if locked {
            guard let stamp = try? String(contentsOf: markerURL, encoding: .utf8) else { throw RealProfileError.locked(browser) }
            return "\(browser) is open, so Rick reused the login copy from \(stamp)."
        }
        for file in staged {
            for sidecar in ["-journal", "-wal", "-shm"] { try? fm.removeItem(atPath: file.final.path + sidecar) }
            _ = try fm.replaceItemAt(file.final, withItemAt: file.temporary)
        }
        staged = []
        try ISO8601DateFormatter().string(from: .now).write(to: markerURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
        return nil
    }

    /// Consent off: the copy, and whatever the browser stored on top of it, goes.
    static func delete(_ destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else { return }
        do { try fm.removeItem(at: destination) } catch { throw RealProfileError.notRemoved(error.localizedDescription) }
        guard !fm.fileExists(atPath: destination.path) else { throw RealProfileError.notRemoved("it is still there") }
    }

    static func secureFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
    }

    /// The profile the user last browsed in, since that is where the signed-in session usually lives.
    static func lastUsedProfile(in userData: URL) -> String {
        guard let data = try? Data(contentsOf: userData.appending(path: "Local State")),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = (state["profile"] as? [String: Any])?["last_used"] as? String,
              name.wholeMatch(of: /Default|Profile \d+/) != nil else { return "Default" }
        return name
    }

    /// SQLite's online backup folds committed state into a consistent file and fails, rather than tearing, when the browser holds the database.
    private static func backup(_ source: URL, to destination: URL) throws {
        var from: OpaquePointer?, to: OpaquePointer?
        defer { sqlite3_close(from); sqlite3_close(to) }
        guard sqlite3_open_v2(source.path, &from, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(destination.path, &to, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw RealProfileError.unreadable(source.lastPathComponent)
        }
        sqlite3_busy_timeout(from, 1500)
        guard let copy = sqlite3_backup_init(to, "main", from, "main") else { throw RealProfileError.unreadable(source.lastPathComponent) }
        let result = sqlite3_backup_step(copy, -1)
        sqlite3_backup_finish(copy)
        switch result {
        case SQLITE_DONE: return
        case SQLITE_BUSY, SQLITE_LOCKED: throw RealProfileError.locked("")
        default: throw RealProfileError.unreadable(source.lastPathComponent)
        }
    }
}
