import Compression
import Foundation
import RStore

/// What an import found, before any of it is stored. Credentials stay in this value only until the importer hands them to the Keychain.
struct BrowserImportBatch: Sendable {
    var bookmarks: [BookmarkItem] = []
    var history: [HistoryItem] = []
    var cookies: [CookieBackup.Entry] = []
    var credentials: [ImportedCredential] = []
    /// Logins that were not https or had no password, which the vault does not keep.
    var skippedCredentials = 0
    var notes: [String] = []

    /// Most history entries kept from one import, newest first.
    static let historyLimit = 20_000
}

enum BrowserImportError: Error, LocalizedError, Equatable {
    case notAnExport, empty, tooLarge
    case needsFullDiskAccess(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .notAnExport: "That file is not a ZIP exported from Safari. In Safari on a Mac, choose File, Export Browsing Data to File. On an iPhone, use Settings, Apps, Safari, Export."
        case .empty: "Nothing to import was found in that file."
        case .tooLarge: "That export is larger than Rick can read at once."
        case .needsFullDiskAccess(let browser): "Rick cannot read \(browser) until it has Full Disk Access. Either allow it in System Settings, Privacy and Security, Full Disk Access, or export your data from \(browser) (File, Export Browsing Data to File) and import that ZIP instead."
        case .unreadable(let what): "Rick could not read \(what)."
        }
    }
}

/// A ZIP file read in memory: nothing is ever written to disk, so there is no extraction to clean up. Stored and deflated entries only, which is what Safari writes.
/// Entry sizes are checked against `entryLimit` before inflating, so a hostile archive cannot ask for more memory than that.
struct ZipArchive {
    struct Entry { let name: String, method: UInt16, packed: Int, size: Int, offset: Int }
    static let entryLimit = 512 * 1024 * 1024

    /// Little-endian reads at an offset from the start of the file.
    private struct Bytes {
        let data: Data
        var count: Int { data.count }
        subscript(_ at: Int) -> UInt8 { data[data.startIndex + at] }
        func u16(_ at: Int) -> Int { Int(self[at]) | Int(self[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        func slice(_ at: Int, _ length: Int) -> Data { data[(data.startIndex + at)..<(data.startIndex + at + length)] }
    }

    private let data: Bytes
    let entries: [Entry]

    init(contentsOf url: URL) throws {
        let data = Bytes(data: try Data(contentsOf: url, options: .mappedIfSafe))
        self.data = data
        guard data.count >= 22 else { throw BrowserImportError.notAnExport }
        // The end-of-central-directory record is at most 65535 comment bytes from the end: an O(65557) backwards scan.
        var end = data.count - 22
        let floor = max(0, data.count - 22 - 65535)
        while end >= floor, !(data[end] == 0x50 && data[end + 1] == 0x4B && data[end + 2] == 0x05 && data[end + 3] == 0x06) { end -= 1 }
        guard end >= floor else { throw BrowserImportError.notAnExport }
        let count = data.u16(end + 10), directory = data.u32(end + 16)
        guard count != 0xFFFF, directory != 0xFFFF_FFFF else { throw BrowserImportError.tooLarge }
        var found: [Entry] = [], at = directory
        for _ in 0..<count {
            guard at + 46 <= data.count, data.u32(at) == 0x0201_4B50 else { throw BrowserImportError.notAnExport }
            let (nameLength, extra, comment) = (data.u16(at + 28), data.u16(at + 30), data.u16(at + 32))
            guard at + 46 + nameLength <= data.count else { throw BrowserImportError.notAnExport }
            let name = String(decoding: data.slice(at + 46, nameLength), as: UTF8.self)
            found.append(Entry(name: name, method: UInt16(data.u16(at + 10)), packed: data.u32(at + 20), size: data.u32(at + 24), offset: data.u32(at + 42)))
            at += 46 + nameLength + extra + comment
        }
        entries = found
    }

    func read(_ entry: Entry) throws -> Data {
        guard entry.size <= Self.entryLimit, entry.offset + 30 <= data.count, data.u32(entry.offset) == 0x0403_4B50 else { throw BrowserImportError.tooLarge }
        let start = entry.offset + 30 + data.u16(entry.offset + 26) + data.u16(entry.offset + 28)
        guard start + entry.packed <= data.count else { throw BrowserImportError.notAnExport }
        let packed = data.slice(start, entry.packed)
        switch entry.method {
        case 0: return packed
        case 8:
            guard entry.size > 0 else { return Data() }
            var out = Data(count: entry.size)
            let written = out.withUnsafeMutableBytes { destination in
                packed.withUnsafeBytes { source in
                    compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, entry.size, source.bindMemory(to: UInt8.self).baseAddress!, entry.packed, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.size else { throw BrowserImportError.unreadable(entry.name) }
            return out
        default: throw BrowserImportError.notAnExport
        }
    }
}

/// The ZIP Safari writes for "Export Browsing Data": `Bookmarks.html`, `History.json` (one per profile), `Passwords.csv`, and files Rick ignores (payment cards, extensions).
/// File names are localized, so a file is told apart by its extension and, for JSON, by `metadata.data_type`. Payment cards are never decoded into anything.
enum SafariExport {
    static func read(zip url: URL) throws -> BrowserImportBatch {
        let archive = try ZipArchive(contentsOf: url)
        var batch = BrowserImportBatch()
        for entry in archive.entries where !entry.name.hasSuffix("/") && !entry.name.contains("..") {
            switch (entry.name as NSString).pathExtension.lowercased() {
            case "html":
                batch.bookmarks += bookmarks(html: String(decoding: try archive.read(entry), as: UTF8.self))
            case "csv":
                let found = credentials(csv: String(decoding: try archive.read(entry), as: UTF8.self))
                batch.credentials += found.kept
                batch.skippedCredentials += found.skipped
            case "json":
                batch.history += history(json: try archive.read(entry))
            default: continue
            }
        }
        batch.history = Array(batch.history.sorted { $0.lastVisit > $1.lastVisit }.prefix(BrowserImportBatch.historyLimit))
        guard !(batch.bookmarks.isEmpty && batch.history.isEmpty && batch.credentials.isEmpty) else { throw BrowserImportError.empty }
        return batch
    }

    // MARK: Bookmarks.html

    nonisolated(unsafe) private static let token = /(?si)<h3[^>]*>(.*?)<\/h3>|<a\s[^>]*?href="([^"]*)"[^>]*>(.*?)<\/a>|<dl\b[^>]*>|<\/dl>/

    /// The Netscape bookmark format: a folder is an `H3` followed by a `DL` of its items. O(length of the file).
    static func bookmarks(html: String, source: String = "Safari") -> [BookmarkItem] {
        var stack: [String] = [], pending: String?, found: [BookmarkItem] = []
        for match in html.matches(of: token) {
            if let name = match.output.1 {
                pending = decoded(String(name)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let href = match.output.2 {
                let url = decoded(String(href))
                guard let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else { continue }
                found.append(BookmarkItem(url: url, title: decoded(String(match.output.3 ?? "")).trimmingCharacters(in: .whitespacesAndNewlines), folder: stack.filter { !$0.isEmpty }.joined(separator: " / "), source: source))
            } else if match.0.lowercased().hasPrefix("<dl") {
                stack.append(pending ?? "")
                pending = nil
            } else if !stack.isEmpty {
                stack.removeLast()
            }
        }
        return found
    }

    private static func decoded(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacing(/&#(x?)([0-9a-fA-F]+);/) { match in
            Int(match.2, radix: match.1.isEmpty ? 10 : 16).flatMap { UInt32(exactly: $0) }.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(match.0)
        }
        .replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&quot;", with: "\"").replacing("&amp;", with: "&")
    }

    // MARK: History.json

    /// Entries that redirected somewhere else are left out, and a file whose `metadata.data_type` is not `history` (payment cards, extensions) is not read further.
    static func history(json: Data, source: String = "Safari") -> [HistoryItem] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any], (root["metadata"] as? [String: Any])?["data_type"] as? String == "history",
              let items = root["history"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let url = item["url"] as? String, item["destination_url"] == nil, let scheme = URL(string: url)?.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let micros = (item["time_usec"] as? NSNumber)?.doubleValue else { return nil }
            return HistoryItem(url: url, title: item["title"] as? String ?? "", visits: (item["visits_count"] as? Int) ?? 1, lastVisit: Date(timeIntervalSince1970: micros / 1_000_000), source: source)
        }
    }

    // MARK: Passwords.csv

    /// Columns are `Title, URL, Username, Password, Notes, OTPAuth`; the header row is found by name and falls back to that order when it is localized.
    static func credentials(csv: String) -> (kept: [ImportedCredential], skipped: Int) {
        let rows = parse(csv: csv)
        guard let header = rows.first else { return ([], 0) }
        func column(_ name: String, _ fallback: Int) -> Int { header.firstIndex { $0.lowercased() == name } ?? fallback }
        let (url, user, password) = (column("url", 1), column("username", 2), column("password", 3))
        var kept: [ImportedCredential] = [], skipped = 0
        for row in rows.dropFirst() where row.count > max(url, user, password) {
            if let origin = BrowserVault.origin(of: row[url]), !row[password].isEmpty { kept.append(ImportedCredential(origin: origin, username: row[user], password: row[password])) } else { skipped += 1 }
        }
        return (kept, skipped)
    }

    /// RFC 4180: quoted fields may hold commas, quotes (doubled) and line breaks. O(length).
    static func parse(csv: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
        var characters = csv.unicodeScalars.makeIterator(), next = characters.next()
        while let scalar = next {
            next = characters.next()
            if quoted {
                if scalar == "\"" { if next == "\"" { field.unicodeScalars.append(scalar); next = characters.next() } else { quoted = false } } else { field.unicodeScalars.append(scalar) }
            } else if scalar == "\"" { quoted = true }
            else if scalar == "," { row.append(field); field = "" }
            else if scalar == "\n" || scalar == "\r" {
                if scalar == "\r", next == "\n" { next = characters.next() }
                row.append(field); field = ""
                if row != [""] { rows.append(row) }
                row = []
            } else { field.unicodeScalars.append(scalar) }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }
}
