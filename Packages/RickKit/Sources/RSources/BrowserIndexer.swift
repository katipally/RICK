import Foundation
import GRDB
import RHome

/// Safari and Chromium-family history (Chrome, Brave, Edge, Arc, Vivaldi, Chromium), read in place or from a private copy and indexed by visit id, so a pass costs the new visits.
struct BrowserIndexer: Sendable {
    struct History: Sendable {
        enum Kind: Sendable { case safari, chromium }
        var id: String
        var kind: Kind
        var url: URL
    }

    struct Visit: Sendable {
        var id: Int64
        var at: Int64
        var title: String
        var url: String
    }

    /// Most visits read from one history in one pass; the rest follow on the next.
    static let batch = 20_000
    private static let roots = ["Google/Chrome", "Google/Chrome Beta", "Chromium", "BraveSoftware/Brave-Browser", "Google/Chrome Dev", "Google/Chrome Canary", "BraveSoftware/Brave-Browser-Beta", "Microsoft Edge", "Microsoft Edge Beta", "Microsoft Edge Dev", "Arc/User Data", "Vivaldi"]

    let database: SourceDatabase
    let graph: PersonalGraph?
    let redactor: Redactor

    /// Every history file on this Mac. O(profiles).
    static func histories(home: URL = .homeDirectory) -> [History] {
        let fm = FileManager.default
        var found: [History] = []
        let safari = home.appendingPathComponent("Library/Safari/History.db")
        if SQLiteAccess.access(safari) != .missing { found.append(History(id: "safari", kind: .safari, url: safari)) }
        let support = home.appendingPathComponent("Library/Application Support")
        for root in roots {
            let base = support.appendingPathComponent(root)
            for profile in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] where profile == "Default" || profile.hasPrefix("Profile ") {
                let file = base.appendingPathComponent(profile).appendingPathComponent("History")
                if fm.fileExists(atPath: file.path) { found.append(History(id: "\(root)/\(profile)", kind: .chromium, url: file)) }
            }
        }
        return found
    }

    /// Indexes the visits after each history's cursor that fall inside the retention window. Returns how many were stored.
    @discardableResult
    func run(_ histories: [History], since cutoff: Date) async throws -> Int {
        var stored = 0
        for history in histories where SQLiteAccess.canRead(history.url) {
            try Task.checkCancellation()
            do { stored += try await index(history, since: cutoff) }
            catch is CancellationError { throw CancellationError() }
            catch { RickLog.error("Could not index \(history.id) history, moving on to the next: \(error.localizedDescription)") }
        }
        return stored
    }

    private func index(_ history: History, since cutoff: Date) async throws -> Int {
        let (cursorKey, stampKey) = ("browser:" + history.id, "browser:" + history.id + ":stamp")
        let stamp = SQLiteAccess.stamp(history.url)
        guard try await database.cursor(stampKey) != stamp else { return 0 }
        let after = try await database.cursor(cursorKey) ?? 0
        let floor = SourceDatabase.seconds(cutoff)
        let (scan, newest) = try await SourceDatabase.offCooperativePool { [after] in
            let read = { (db: Database) throws -> (SourceScan<Visit>, Int64) in
                let (table, floorTime) = history.kind == .safari ? ("history_visits", floor - SQLiteAccess.cocoaEpoch) : ("visits", (floor + SQLiteAccess.webkitEpoch) * 1_000_000)
                let newest = try Int64.fetchOne(db, sql: "SELECT coalesce(max(id), 0) FROM \(table)") ?? 0
                // A cursor past the newest visit means the profile was reset, so it is rederived from the retention window instead of waiting for ids to catch up.
                let start = after <= newest ? after : try Int64.fetchOne(db, sql: "SELECT coalesce(max(id), 0) FROM \(table) WHERE visit_time < ?", arguments: [floorTime]) ?? 0
                let sql: String, arguments: StatementArguments
                switch history.kind {
                case .safari:
                    sql = """
                        SELECT v.id, v.visit_time + ? AS t, coalesce(v.title, '') AS title, i.url FROM history_visits v JOIN history_items i ON i.id = v.history_item
                        WHERE v.id > ? AND v.visit_time >= ? ORDER BY v.id LIMIT ?
                        """
                    arguments = [SQLiteAccess.cocoaEpoch, start, floorTime, Self.batch]
                case .chromium:
                    sql = """
                        SELECT v.id, (v.visit_time / 1000000) - ? AS t, coalesce(u.title, '') AS title, u.url FROM visits v JOIN urls u ON u.id = v.url
                        WHERE v.id > ? AND v.visit_time >= ? ORDER BY v.id LIMIT ?
                        """
                    arguments = [SQLiteAccess.webkitEpoch, start, floorTime, Self.batch]
                }
                let scan = try SourceScan(Row.fetchCursor(db, sql: sql, arguments: arguments), "browser visit") { row in
                    Visit(id: try row.decode(forColumn: "id"), at: Int64(try row.decode(forColumn: "t") as Double), title: try row.decode(forColumn: "title"), url: try row.decode(forColumn: "url"))
                }
                return (scan, newest)
            }
            // Safari's log is a write-ahead log that a reader does not block, so it is read in place; Chromium locks its file, so it is read from a copy.
            if history.kind == .safari, let source = try? SQLiteAccess.readOnly(history.url) { return try source.read(read) }
            return try SQLiteAccess.copied(history.url, read)
        }
        let kept = scan.items.compactMap(entry)
        var hosts: [String: (count: Int, last: Int64)] = [:]
        for entry in kept {
            let seen = hosts[entry.host] ?? (0, 0)
            hosts[entry.host] = (seen.count + 1, max(seen.last, entry.at))
        }
        try await database.writer.write { db in
            for entry in kept {
                try db.cachedStatement(sql: "INSERT INTO browser (browser, ts, host, title, url) VALUES (?, ?, ?, ?, ?)").execute(arguments: [history.id, entry.at, entry.host, entry.title, entry.url])
            }
            try SourceDatabase.setCursor(db, "browser:" + history.id, scan.lastID ?? newest)
            // A history that was cut at the batch limit has more to read, so its stamp is not kept and the next pass continues.
            if scan.scanned < Self.batch { try SourceDatabase.setCursor(db, "browser:" + history.id + ":stamp", stamp) }
        }
        try await graph?.record(hosts.filter { $0.value.count >= 5 }.map { host, seen in
            [Mention(kind: .topic, key: Identifier.name(host, kind: "topic"), name: host, origin: .browser, at: SourceDatabase.date(seen.last), weight: seen.count)]
        })
        return kept.count
    }

    private struct Entry { var host: String, at: Int64, title: String, url: String }

    /// Web pages only, with the query and fragment dropped from the address and secrets blanked from the title.
    private func entry(_ visit: Visit) -> Entry? {
        guard let parts = URLComponents(string: visit.url), parts.scheme == "http" || parts.scheme == "https", let host = parts.host, let url = redactor.redact(url: visit.url) else { return nil }
        let name = host.lowercased()
        return Entry(host: name.hasPrefix("www.") ? String(name.dropFirst(4)) : name, at: visit.at, title: redactor.redact(String(visit.title.prefix(300))), url: url)
    }
}
