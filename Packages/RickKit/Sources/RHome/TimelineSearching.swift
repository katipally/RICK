import Foundation

/// A stretch of screen time that matched a search, with the frame that matched best.
public struct TimelineHit: Sendable, Equatable {
    public let frameID: Int64
    public let segmentID: Int64
    public let time: Date
    public let bundleID: String
    public let app: String
    public let windowTitle: String
    public let url: String?
    /// Text around the match. A keyword match wraps each matched word in U+0001 and U+0002; a meaning-only match carries the start of the segment's text.
    public let snippet: String

    public init(frameID: Int64, segmentID: Int64, time: Date, bundleID: String, app: String, windowTitle: String, url: String?, snippet: String) {
        self.frameID = frameID
        self.segmentID = segmentID
        self.time = time
        self.bundleID = bundleID
        self.app = app
        self.windowTitle = windowTitle
        self.url = url
        self.snippet = snippet
    }
}

public struct TimelineSearchResult: Sendable, Equatable {
    public let hits: [TimelineHit]
    /// True when only words were matched, because this Mac has no sentence model for the language.
    public let keywordOnly: Bool

    public init(hits: [TimelineHit], keywordOnly: Bool) {
        self.hits = hits
        self.keywordOnly = keywordOnly
    }
}

/// Where the picture of a frame lives. A still exists for the newest minutes, a video chunk after that.
public enum TimelineImage: Sendable, Equatable {
    case still(URL)
    case chunk(URL, presentationMS: Int)
    /// Past retention, deleted by hand, or the file is gone; the frame's text and metadata remain.
    case missing
}

public struct TimelineFrame: Sendable, Equatable {
    public let id: Int64
    public let segmentID: Int64
    public let time: Date
    public let bundleID: String
    public let app: String
    public let windowTitle: String
    public let url: String?
    /// The text the screen held; when this frame repeated the one before it, that earlier frame's text.
    public let text: String?
    public let width: Int
    public let height: Int
    public let image: TimelineImage

    public init(id: Int64, segmentID: Int64, time: Date, bundleID: String, app: String, windowTitle: String, url: String?, text: String?, width: Int, height: Int, image: TimelineImage) {
        self.id = id
        self.segmentID = segmentID
        self.time = time
        self.bundleID = bundleID
        self.app = app
        self.windowTitle = windowTitle
        self.url = url
        self.text = text
        self.width = width
        self.height = height
        self.image = image
    }
}

/// Where the time went over a range, worked out from segments with no model.
public struct TimelineActivity: Sendable, Equatable {
    /// A window title or a web host and the seconds spent on it.
    public struct Place: Sendable, Equatable {
        public let name: String
        public let seconds: Int

        public init(name: String, seconds: Int) {
            self.name = name
            self.seconds = seconds
        }
    }

    public struct AppTime: Sendable, Equatable {
        public let bundleID: String
        public let app: String
        public let seconds: Int
        /// What took the most time inside the app, most first.
        public let titles: [Place]
        public let hosts: [Place]

        public init(bundleID: String, app: String, seconds: Int, titles: [Place], hosts: [Place]) {
            self.bundleID = bundleID
            self.app = app
            self.seconds = seconds
            self.titles = titles
            self.hosts = hosts
        }
    }

    /// Most time first.
    public let apps: [AppTime]
    /// Seconds of the range that were captured, all apps together.
    public let seconds: Int

    public init(apps: [AppTime], seconds: Int) {
        self.apps = apps
        self.seconds = seconds
    }
}

/// A stretch of screen time near a moment, with a frame to open it by.
public struct TimelineMoment: Sendable, Equatable {
    public let segmentID: Int64
    /// The frame of the segment nearest the moment, nil when the segment has no frames left.
    public let frameID: Int64?
    public let bundleID: String
    public let app: String
    public let windowTitle: String
    public let url: String?
    public let start: Date
    public let end: Date
    /// The start of the segment's text, one line.
    public let snippet: String

    public init(segmentID: Int64, frameID: Int64?, bundleID: String, app: String, windowTitle: String, url: String?, start: Date, end: Date, snippet: String) {
        self.segmentID = segmentID
        self.frameID = frameID
        self.bundleID = bundleID
        self.app = app
        self.windowTitle = windowTitle
        self.url = url
        self.start = start
        self.end = end
        self.snippet = snippet
    }
}

/// Whether a stored row from this app and window may be shown, by the capture rules as they stand now: an app excluded after the capture, a sensitive app, Rick itself and a private window say no.
public typealias TimelineVisibility = @Sendable (_ bundleID: String, _ app: String, _ windowTitle: String) -> Bool

public struct TimelineUnsupported: Error, LocalizedError {
    public init() {}
    public var errorDescription: String? { "This Time Travel store cannot do that." }
}

/// What the tools read of Time Travel, so `RTools` never imports the database. `RTimeline.TimelineStore` is the implementation.
public protocol TimelineSearching: Sendable {
    /// Segments ranked by words and meaning together, best first, at most `limit` (clamped to 1...50). `app` is a name or bundle id.
    /// A query of fewer than three characters lists the newest segments instead. Gap segments are never returned.
    func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int) async throws -> TimelineSearchResult
    /// The same, skipping the first `offset` ranked segments, to page.
    func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int, offset: Int) async throws -> TimelineSearchResult
    /// The frame with this id, nil when it was deleted.
    func frame(id: Int64) async throws -> TimelineFrame?
    /// Time per app, with the windows and sites that took the most, over `from..<to`. `app` is a name or bundle id.
    func activity(from: Date, to: Date, app: String?) async throws -> TimelineActivity
    /// The same, counting only the segments `visible` accepts, so a hidden app or window leaves no seconds, title or site behind.
    func activity(from: Date, to: Date, app: String?, visible: TimelineVisibility) async throws -> TimelineActivity
    /// Up to 10 segments nearest `time` within `minutes` either side of it, oldest first.
    func around(_ time: Date, minutes: Int) async throws -> [TimelineMoment]
}

extension TimelineSearching {
    public func search(_ query: String, from: Date?, to: Date?, app: String?, limit: Int, offset: Int) async throws -> TimelineSearchResult {
        let found = try await search(query, from: from, to: to, app: app, limit: limit + offset)
        return TimelineSearchResult(hits: Array(found.hits.dropFirst(offset)), keywordOnly: found.keywordOnly)
    }
    public func activity(from: Date, to: Date, app: String?) async throws -> TimelineActivity { throw TimelineUnsupported() }
    /// For a store that cannot filter its segments: whole apps and window titles are dropped, and an app that lost a title loses its sites too, since a site cannot be told from the window it was in.
    public func activity(from: Date, to: Date, app: String?, visible: TimelineVisibility) async throws -> TimelineActivity {
        let found = try await activity(from: from, to: to, app: app)
        let apps = found.apps.filter { visible($0.bundleID, $0.app, "") }.map { entry in
            let titles = entry.titles.filter { visible(entry.bundleID, entry.app, $0.name) }
            return TimelineActivity.AppTime(bundleID: entry.bundleID, app: entry.app, seconds: entry.seconds, titles: titles, hosts: titles.count == entry.titles.count ? entry.hosts : [])
        }
        return TimelineActivity(apps: apps, seconds: apps.reduce(0) { $0 + $1.seconds })
    }
    public func around(_ time: Date, minutes: Int) async throws -> [TimelineMoment] { throw TimelineUnsupported() }
}
