import Foundation
import GRDB

/// A frame as a scrubber needs it: when it was taken and which segment, so which app, it belongs to. No text and no picture.
public struct TimelineFrameRow: Sendable, Equatable {
    public let id: Int64
    public let segmentID: Int64
    public let time: Date

    public init(id: Int64, segmentID: Int64, time: Date) {
        self.id = id
        self.segmentID = segmentID
        self.time = time
    }
}

/// A segment without its text. A gap has no app and says why nothing was captured in `gapReason`.
public struct TimelineSegmentRow: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let isGap: Bool
    public let gapReason: String?
    public let bundleID: String
    public let appName: String
    public let windowTitle: String
    public let url: String?
    public let start: Date
    public let end: Date

    public init(id: Int64, isGap: Bool, gapReason: String?, bundleID: String, appName: String, windowTitle: String, url: String?, start: Date, end: Date) {
        self.id = id
        self.isGap = isGap
        self.gapReason = gapReason
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.url = url
        self.start = start
        self.end = end
    }
}

public struct TimelineApp: Sendable, Equatable, Hashable, Identifiable {
    public let bundleID: String
    public let name: String
    public var id: String { bundleID }

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

extension TimelineStore {
    /// Frames from `interval.start` (included) to `interval.end` (excluded), oldest first, at most `limit`, starting after `after` when given.
    /// Call again with the last row to page through a day: the cursor is the (time, id) pair, so a page costs O(log F + limit) however far in it starts.
    public func frames(in interval: DateInterval, after: TimelineFrameRow? = nil, limit: Int) async throws -> [TimelineFrameRow] {
        let (from, to) = (Self.millis(interval.start), Self.millis(interval.end))
        let limit = max(limit, 1)
        return try await database.writer.read { db in
            let rows: [Row]
            if let after {
                rows = try Row.fetchAll(db, sql: "SELECT id, segment_id, ts FROM frames WHERE (ts, id) > (?, ?) AND ts < ? ORDER BY ts, id LIMIT ?",
                                        arguments: [Self.millis(after.time), after.id, to, limit])
            } else {
                rows = try Row.fetchAll(db, sql: "SELECT id, segment_id, ts FROM frames WHERE ts >= ? AND ts < ? ORDER BY ts, id LIMIT ?", arguments: [from, to, limit])
            }
            return rows.map { TimelineFrameRow(id: $0["id"], segmentID: $0["segment_id"], time: Self.date($0["ts"])) }
        }
    }

    /// The segments, gaps included, whose span overlaps `interval`, oldest first.
    /// A segment reaching into the interval started no earlier than the longest segment before it, so the range on `segments_time` is bounded at both ends and
    /// `end_ts` is checked in the index. Segments last at most `CaptureCadence.segmentLimit`, so that is O(log S + k) plus the few segments starting in that
    /// last stretch.
    public func segments(in interval: DateInterval) async throws -> [TimelineSegmentRow] {
        let (from, to) = (Self.millis(interval.start), Self.millis(interval.end))
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, kind, gap_reason, bundle_id, app_name, window_title, url, start_ts, end_ts
                FROM segments WHERE start_ts >= ? AND start_ts < ? AND end_ts >= ? ORDER BY start_ts, id
                """, arguments: [from - (try Self.longestSegment(db)), to, from]).map {
                TimelineSegmentRow(id: $0["id"], isGap: ($0["kind"] as String) == "gap", gapReason: $0["gap_reason"], bundleID: $0["bundle_id"], appName: $0["app_name"],
                                   windowTitle: $0["window_title"], url: $0["url"], start: Self.date($0["start_ts"]), end: Self.date($0["end_ts"]))
            }
        }
    }

    /// The times of the oldest and the newest frame kept, nil when there are none. O(log F).
    public func span() async throws -> DateInterval? {
        try await database.writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT min(ts) AS first, max(ts) AS last FROM frames"),
                  let first: Int64 = row["first"], let last: Int64 = row["last"] else { return nil }
            return DateInterval(start: Self.date(first), end: Self.date(last))
        }
    }

    /// Every app that has a segment, the most recently seen first. O(segments), so ask when a filter opens, not per keystroke.
    public func apps() async throws -> [TimelineApp] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT bundle_id, app_name, max(start_ts) AS seen FROM segments WHERE kind = 'normal' GROUP BY bundle_id ORDER BY seen DESC")
                .map { TimelineApp(bundleID: $0["bundle_id"], name: $0["app_name"]) }
        }
    }
}
