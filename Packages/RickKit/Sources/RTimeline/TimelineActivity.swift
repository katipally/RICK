import Foundation
import GRDB
import RHome

extension TimelineStore {
    /// Most segments `around` returns.
    static let aroundLimit = 10
    /// Windows and sites listed per app by `activity`.
    static let activityPlaces = 3

    /// Time per app over `from..<to`. One range read of the segments that overlap it, O(log S + k) for k of them, then O(k log k) to rank. No frame, text or model is read.
    public func activity(from: Date, to: Date, app: String?) async throws -> TimelineActivity {
        try await activity(from: from, to: to, app: app, visible: { _, _, _ in true })
    }

    public func activity(from: Date, to: Date, app: String?, visible: TimelineVisibility) async throws -> TimelineActivity {
        guard to > from else { return TimelineActivity(apps: [], seconds: 0) }
        let range = DateInterval(start: from, end: to)
        return Self.aggregate(try await segments(in: range).filter { visible($0.bundleID, $0.appName, $0.windowTitle) }, in: range, app: app)
    }

    /// The segments within `minutes` (1 to 60) either side of `time`, the 10 nearest, oldest first, each with the frame of it nearest `time`.
    /// A range read like `segments(in:)` plus two index probes per segment returned: O(log S + k + 10 log F).
    public func around(_ time: Date, minutes: Int) async throws -> [TimelineMoment] {
        let center = Self.millis(time), reach = Int64(min(max(minutes, 1), 60)) * 60_000
        return try await database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, bundle_id, app_name, window_title, url, start_ts, end_ts, digest
                FROM segments WHERE kind = 'normal' AND start_ts >= ? AND start_ts < ? AND end_ts >= ? ORDER BY start_ts, id
                """, arguments: [center - reach - (try Self.longestSegment(db)), center + reach, center - reach])
            func gap(_ row: Row) -> Int64 {
                let (start, end): (Int64, Int64) = (row["start_ts"], row["end_ts"])
                return center < start ? start - center : center > end ? center - end : 0
            }
            return try rows.sorted { (gap($0), $0["start_ts"] as Int64) < (gap($1), $1["start_ts"] as Int64) }.prefix(Self.aroundLimit).sorted { ($0["start_ts"] as Int64) < ($1["start_ts"] as Int64) }.map { row in
                let (id, start, end): (Int64, Int64, Int64) = (row["id"], row["start_ts"], row["end_ts"])
                let mark = min(max(center, start), end)
                let next = try Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? AND ts >= ? ORDER BY ts LIMIT 1", arguments: [id, mark])
                let last = try Row.fetchOne(db, sql: "SELECT id, ts FROM frames WHERE segment_id = ? AND ts <= ? ORDER BY ts DESC LIMIT 1", arguments: [id, mark])
                let frame = [next, last].compactMap { $0 }.min { abs(($0["ts"] as Int64) - mark) < abs(($1["ts"] as Int64) - mark) }
                return TimelineMoment(segmentID: id, frameID: frame?["id"], bundleID: row["bundle_id"], app: row["app_name"], windowTitle: row["window_title"], url: row["url"],
                                      start: Self.date(start), end: Self.date(end), snippet: String((row["digest"] as String).prefix(200)).replacing("\n", with: " "))
            }
        }
    }

    /// Seconds each app held `range`, a segment counted only for the part inside it, gaps left out. `app` is a name or bundle id. O(k log k).
    static func aggregate(_ rows: [TimelineSegmentRow], in range: DateInterval, app: String?) -> TimelineActivity {
        let wanted = app?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        struct Tally {
            var app: String
            var seconds = 0.0
            var titles: [String: Double] = [:]
            var hosts: [String: Double] = [:]
        }
        var tallies: [String: Tally] = [:]
        for row in rows where !row.isGap && (wanted == nil || row.bundleID == wanted || row.appName.caseInsensitiveCompare(wanted!) == .orderedSame) {
            let seconds = min(row.end, range.end).timeIntervalSince(max(row.start, range.start))
            guard seconds > 0 else { continue }
            tallies[row.bundleID, default: Tally(app: row.appName)].seconds += seconds
            if !row.windowTitle.isEmpty { tallies[row.bundleID]?.titles[row.windowTitle, default: 0] += seconds }
            if let host = row.url.flatMap({ URL(string: $0)?.host() }), !host.isEmpty { tallies[row.bundleID]?.hosts[host, default: 0] += seconds }
        }
        func top(_ places: [String: Double]) -> [TimelineActivity.Place] {
            places.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(activityPlaces).map { TimelineActivity.Place(name: $0.key, seconds: Int($0.value.rounded())) }
        }
        let apps = tallies.sorted { ($1.value.seconds, $0.key) < ($0.value.seconds, $1.key) }
            .map { TimelineActivity.AppTime(bundleID: $0.key, app: $0.value.app, seconds: Int($0.value.seconds.rounded()), titles: top($0.value.titles), hosts: top($0.value.hosts)) }
        return TimelineActivity(apps: apps, seconds: apps.reduce(0) { $0 + $1.seconds })
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
