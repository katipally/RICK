#if os(macOS)
import CommonCrypto
import CryptoKit
import Foundation
import RStore
import Security
import SQLite3

/// The Chromium-family browsers Rick can import from. `support` is the browser's folder under Application Support, and `keychainService` the Keychain item that holds its "Safe Storage" key.
public enum ChromiumFamily: String, CaseIterable, Sendable, Identifiable {
    case chrome, brave, edge, arc, vivaldi, chromium
    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .chrome: "Chrome"
        case .brave: "Brave"
        case .edge: "Edge"
        case .arc: "Arc"
        case .vivaldi: "Vivaldi"
        case .chromium: "Chromium"
        }
    }

    var support: String {
        switch self {
        case .chrome: "Google/Chrome"
        case .brave: "BraveSoftware/Brave-Browser"
        case .edge: "Microsoft Edge"
        case .arc: "Arc/User Data"
        case .vivaldi: "Vivaldi"
        case .chromium: "Chromium"
        }
    }

    /// `<name> Safe Storage`. Chrome, Chromium, Brave, Edge ("Microsoft Edge") and Vivaldi match yt-dlp's macOS lookup and Chromium's keychain_password_mac; Arc follows the pattern but no public source confirms it.
    var keychainService: String {
        switch self {
        case .chrome: "Chrome Safe Storage"
        case .brave: "Brave Safe Storage"
        case .edge: "Microsoft Edge Safe Storage"
        case .arc: "Arc Safe Storage"
        case .vivaldi: "Vivaldi Safe Storage"
        case .chromium: "Chromium Safe Storage"
        }
    }

    /// The families that have a profile folder on this Mac. O(families).
    public static func installed(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [ChromiumFamily] {
        allCases.filter { FileManager.default.fileExists(atPath: userData($0, home: home).appending(path: "Local State").path) }
    }

    static func userData(_ family: ChromiumFamily, home: URL) -> URL { home.appending(path: "Library/Application Support/" + family.support) }
}

/// Chromium's cookie and password encryption on macOS (os_crypt_mac): the key is PBKDF2-HMAC-SHA1 of the Keychain secret with salt `saltysalt`, 1003 rounds, 16 bytes;
/// a value is `v10` and then AES-128-CBC with PKCS7 padding and an IV of sixteen spaces. Salt, rounds, key size, IV and prefix match Chromium's os_crypt_mac.mm (tag 130) and keychain_key_provider.mm.
enum ChromiumCrypto {
    static func key(fromSecret secret: Data) -> Data? {
        var key = Data(count: 16)
        let salt = Array("saltysalt".utf8)
        let status = key.withUnsafeMutableBytes { out in
            secret.withUnsafeBytes { password in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password.bindMemory(to: Int8.self).baseAddress, secret.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                     out.bindMemory(to: UInt8.self).baseAddress, 16)
            }
        }
        return status == kCCSuccess ? key : nil
    }

    static func decrypt(_ blob: Data, key: Data) -> Data? {
        guard blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { return nil }
        let body = blob.dropFirst(3)
        var out = Data(count: body.count + kCCBlockSizeAES128)
        let capacity = out.count
        var moved = 0
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let status = out.withUnsafeMutableBytes { output in
            body.withUnsafeBytes { input in
                key.withUnsafeBytes { key in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), key.baseAddress, key.count, iv, input.baseAddress, body.count, output.baseAddress, capacity, &moved)
                }
            }
        }
        return status == kCCSuccess ? out.prefix(moved) : nil
    }

    /// A cookie database from version 24 on (sqlite_persistent_cookie_store.cc) puts SHA-256 of the host_key in front of the value before encrypting; it is removed when it matches, so older databases read the same way.
    static func cookieValue(_ blob: Data, host: String, key: Data) -> String? {
        guard let plain = decrypt(blob, key: key) else { return nil }
        let digest = Data(SHA256.hash(data: Data(host.utf8)))
        return String(data: plain.prefix(32) == digest ? plain.dropFirst(32) : plain, encoding: .utf8)
    }
}

/// A read-only look at one SQLite file through a private copy, since the browser may hold the original open and a half-written page would read as corruption.
enum SQLiteCopy {
    /// `rows` maps each result row, and `nil` skips it. O(rows) after the copy.
    static func read<T>(_ file: URL, _ sql: String, _ bind: [Int64] = [], _ rows: (OpaquePointer) -> T?) throws -> [T] {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "rick-import-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let copy = folder.appending(path: "db")
        try fm.copyItem(at: file, to: copy)
        for sidecar in ["-wal", "-shm", "-journal"] where fm.fileExists(atPath: file.path + sidecar) { try? fm.copyItem(atPath: file.path + sidecar, toPath: copy.path + sidecar) }
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw BrowserImportError.unreadable(file.lastPathComponent)
        }
        for (index, value) in bind.enumerated() { sqlite3_bind_int64(statement, Int32(index + 1), value) }
        var out: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW, let row = statement { if let item = rows(row) { out.append(item) } }
        return out
    }

    static func text(_ row: OpaquePointer, _ column: Int32) -> String { sqlite3_column_text(row, column).map { String(cString: $0) } ?? "" }
    static func int(_ row: OpaquePointer, _ column: Int32) -> Int64 { sqlite3_column_int64(row, column) }
    static func data(_ row: OpaquePointer, _ column: Int32) -> Data {
        sqlite3_column_blob(row, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(row, column))) } ?? Data()
    }
}

/// Reads one Chromium-family profile. Bookmarks and history need nothing but the files; cookies and passwords need the browser's Safe Storage key, which makes macOS ask the person
/// to allow it. If they decline, the rest is still imported and the note says what was left out.
enum ChromiumImport {
    private static let webkitEpoch = 11_644_473_600.0

    static func read(_ family: ChromiumFamily, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> BrowserImportBatch {
        let userData = ChromiumFamily.userData(family, home: home)
        guard FileManager.default.fileExists(atPath: userData.path) else { throw BrowserImportError.unreadable("\(family.name)'s profile") }
        let profile = userData.appending(path: lastUsedProfile(in: userData))
        var batch = BrowserImportBatch()
        let source = family.name
        if let json = try? Data(contentsOf: profile.appending(path: "Bookmarks")) { batch.bookmarks = bookmarks(json: json, source: source) }
        do { batch.history = try history(profile.appending(path: "History"), source: source) } catch { batch.notes.append("\(source) history could not be read. Quit \(source) and try again.") }
        do {
            guard let secret = try safeStorageSecret(family), let key = ChromiumCrypto.key(fromSecret: secret) else { throw BrowserImportError.unreadable("\(source)'s Safe Storage key") }
            let network = profile.appending(path: "Network/Cookies")
            do { batch.cookies = try cookies(FileManager.default.fileExists(atPath: network.path) ? network : profile.appending(path: "Cookies"), key: key) } catch { batch.notes.append("\(source) cookies could not be read.") }
            do {
                let found = try logins(profile.appending(path: "Login Data"), key: key)
                batch.credentials = found.kept
                batch.skippedCredentials = found.skipped
            } catch { batch.notes.append("\(source) passwords could not be read.") }
        } catch {
            batch.notes.append("Cookies and passwords were skipped because macOS did not give Rick \(source)'s Keychain key.")
        }
        guard !(batch.bookmarks.isEmpty && batch.history.isEmpty && batch.cookies.isEmpty && batch.credentials.isEmpty) else { throw BrowserImportError.empty }
        return batch
    }

    /// The profile the person last browsed in, since that is where the signed-in session usually lives.
    static func lastUsedProfile(in userData: URL) -> String {
        guard let data = try? Data(contentsOf: userData.appending(path: "Local State")),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = (state["profile"] as? [String: Any])?["last_used"] as? String,
              name.wholeMatch(of: /Default|Profile \d+/) != nil else { return "Default" }
        return name
    }

    /// The Safe Storage secret. Nil when the browser never made one. Throws when the person declined or the Keychain is locked. Blocks while macOS asks, so run it off the main actor.
    private static func safeStorageSecret(_ family: ChromiumFamily) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: family.keychainService, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError(status: status) }
        return result as? Data
    }

    static func bookmarks(json: Data, source: String) -> [BookmarkItem] {
        guard let roots = (try? JSONSerialization.jsonObject(with: json) as? [String: Any])?["roots"] as? [String: Any] else { return [] }
        var found: [BookmarkItem] = []
        func walk(_ node: [String: Any], _ path: [String]) {
            switch node["type"] as? String {
            case "url":
                guard let url = node["url"] as? String, let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
                let added = (node["date_added"] as? String).flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1_000_000 - webkitEpoch) }
                found.append(BookmarkItem(url: url, title: node["name"] as? String ?? "", folder: path.joined(separator: " / "), source: source, addedAt: added))
            case "folder":
                for child in node["children"] as? [[String: Any]] ?? [] { walk(child, path + [node["name"] as? String ?? ""]) }
            default: return
            }
        }
        for key in ["bookmark_bar", "other", "synced"] { (roots[key] as? [String: Any]).map { walk($0, []) } }
        return found
    }

    private static func history(_ file: URL, source: String) throws -> [HistoryItem] {
        try SQLiteCopy.read(file, "SELECT url, title, visit_count, last_visit_time FROM urls WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT ?", [Int64(BrowserImportBatch.historyLimit)]) { row in
            let url = SQLiteCopy.text(row, 0)
            guard let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
            return HistoryItem(url: url, title: SQLiteCopy.text(row, 1), visits: Int(SQLiteCopy.int(row, 2)), lastVisit: Date(timeIntervalSince1970: Double(SQLiteCopy.int(row, 3)) / 1_000_000 - webkitEpoch), source: source)
        }
    }

    private static func cookies(_ file: URL, key: Data) throws -> [CookieBackup.Entry] {
        let now = Date.now
        return try SQLiteCopy.read(file, "SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly, samesite FROM cookies", []) { row in
            let (host, name) = (SQLiteCopy.text(row, 0), SQLiteCopy.text(row, 1))
            let encrypted = SQLiteCopy.data(row, 3)
            guard let value = encrypted.isEmpty ? SQLiteCopy.text(row, 2) : ChromiumCrypto.cookieValue(encrypted, host: host, key: key) else { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: host, .path: SQLiteCopy.text(row, 4)]
            let expires = SQLiteCopy.int(row, 5)
            if expires > 0 {
                let date = Date(timeIntervalSince1970: Double(expires) / 1_000_000 - webkitEpoch)
                guard date > now else { return nil }
                properties[.expires] = date
            }
            if SQLiteCopy.int(row, 6) != 0 { properties[.secure] = "TRUE" }
            if SQLiteCopy.int(row, 7) != 0 { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            switch SQLiteCopy.int(row, 8) {
            case 1: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
            case 2: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
            default: break
            }
            return HTTPCookie(properties: properties).map(CookieBackup.Entry.init)
        }
    }

    private static func logins(_ file: URL, key: Data) throws -> (kept: [ImportedCredential], skipped: Int) {
        var skipped = 0
        let kept: [ImportedCredential] = try SQLiteCopy.read(file, "SELECT origin_url, username_value, password_value FROM logins WHERE blacklisted_by_user = 0", []) { row in
            guard let origin = BrowserVault.origin(of: SQLiteCopy.text(row, 0)), let password = ChromiumCrypto.decrypt(SQLiteCopy.data(row, 2), key: key).flatMap({ String(data: $0, encoding: .utf8) }), !password.isEmpty else {
                skipped += 1
                return nil
            }
            return ImportedCredential(origin: origin, username: SQLiteCopy.text(row, 1), password: password)
        }
        return (kept, skipped)
    }
}

/// Safari on this Mac. Its bookmarks and history sit in a folder macOS protects, so reading them needs Full Disk Access; without it the error says so and points at Safari's own export,
/// which both platforms import. Safari's cookies are in a binary format Rick does not parse: logins from Safari come with the export's saved passwords, not as cookies.
enum SafariLocal {
    private static let cocoaEpoch = 978_307_200.0

    static func read(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> BrowserImportBatch {
        let folder = home.appending(path: "Library/Safari")
        var batch = BrowserImportBatch()
        do {
            batch.bookmarks = bookmarks(plist: try Data(contentsOf: folder.appending(path: "Bookmarks.plist")))
            batch.history = try SQLiteCopy.read(folder.appending(path: "History.db"), """
                SELECT i.url, coalesce(max(v.title), ''), i.visit_count, max(v.visit_time) FROM history_items i JOIN history_visits v ON v.history_item = i.id
                GROUP BY i.id ORDER BY max(v.visit_time) DESC LIMIT ?
                """, [Int64(BrowserImportBatch.historyLimit)]) { row in
                let url = SQLiteCopy.text(row, 0)
                guard let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
                return HistoryItem(url: url, title: SQLiteCopy.text(row, 1), visits: Int(SQLiteCopy.int(row, 2)), lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(row, 3) + cocoaEpoch), source: "Safari")
            }
        } catch {
            if isPermission(error) { throw BrowserImportError.needsFullDiskAccess("Safari") }
            throw error
        }
        guard !(batch.bookmarks.isEmpty && batch.history.isEmpty) else { throw BrowserImportError.empty }
        return batch
    }

    private static func isPermission(_ error: any Error) -> Bool {
        let nsError = error as NSError
        let underlying = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        return nsError.code == NSFileReadNoPermissionError || [Int(EPERM), Int(EACCES)].contains(nsError.code) || [Int(EPERM), Int(EACCES)].contains(underlying ?? 0)
    }

    static func bookmarks(plist: Data) -> [BookmarkItem] {
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { return [] }
        var found: [BookmarkItem] = []
        func walk(_ node: [String: Any], _ path: [String]) {
            switch node["WebBookmarkType"] as? String {
            case "WebBookmarkTypeLeaf":
                guard let url = node["URLString"] as? String, let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
                found.append(BookmarkItem(url: url, title: (node["URIDictionary"] as? [String: Any])?["title"] as? String ?? "", folder: path.joined(separator: " / "), source: "Safari"))
            case "WebBookmarkTypeList":
                let title = node["Title"] as? String ?? ""
                let name = title == "com.apple.ReadingList" ? "Reading List" : title
                for child in node["Children"] as? [[String: Any]] ?? [] { walk(child, name.isEmpty ? path : path + [name]) }
            default: return
            }
        }
        walk(root, [])
        return found
    }
}
#endif
