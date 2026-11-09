import Foundation

/// A span of screen time that shares one app, window title, URL and display. A gap segment records time nothing was captured, and why.
public struct NewSegment: Sendable, Equatable {
    public enum Kind: String, Sendable { case normal, gap }

    public var kind: Kind
    /// `paused`, `locked`, `excluded`, `permission` or `thermal`; only for a gap.
    public var gapReason: String?
    public var bundleID: String
    public var appName: String
    public var windowTitle: String
    public var url: String?
    public var displayID: Int64
    public var start: Date

    public init(kind: Kind = .normal, gapReason: String? = nil, bundleID: String, appName: String, windowTitle: String = "", url: String? = nil, displayID: Int64, start: Date) {
        self.kind = kind
        self.gapReason = gapReason
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.url = url
        self.displayID = displayID
        self.start = start
    }

    public static func gap(_ reason: String, start: Date) -> NewSegment {
        NewSegment(kind: .gap, gapReason: reason, bundleID: "", appName: "", displayID: 0, start: start)
    }
}

public struct NewFrame: Sendable, Equatable {
    public enum TextSource: String, Sendable { case ax, ocr, none }

    public var time: Date
    public var segmentID: Int64
    public var trigger: String
    /// Nil when the text equals the segment's previous frame, so it is stored and indexed once.
    public var text: String?
    public var textSource: TextSource
    public var width: Int
    public var height: Int
    /// Path of the HEIC still relative to the timeline folder, under `TimelineStore.dayFolder(for:)`.
    public var still: String

    public init(time: Date, segmentID: Int64, trigger: String, text: String?, textSource: TextSource, width: Int, height: Int, still: String) {
        self.time = time
        self.segmentID = segmentID
        self.trigger = trigger
        self.text = text
        self.textSource = textSource
        self.width = width
        self.height = height
        self.still = still
    }
}

/// A frame still waiting to be folded into a video chunk.
public struct PendingStill: Sendable, Equatable {
    public let frameID: Int64
    public let time: Date
    public let still: String
    public let width: Int
    public let height: Int
}

/// A finished video chunk file. `bytes` is its size on disk.
public struct NewChunk: Sendable, Equatable {
    public var path: String
    public var start: Date
    public var end: Date
    public var bytes: Int64

    public init(path: String, start: Date, end: Date, bytes: Int64) {
        self.path = path
        self.start = start
        self.end = end
        self.bytes = bytes
    }
}

/// Where a frame sits in its chunk.
public struct ChunkedFrame: Sendable, Equatable {
    public var frameID: Int64
    public var ordinal: Int
    public var presentationMS: Int

    public init(frameID: Int64, ordinal: Int, presentationMS: Int) {
        self.frameID = frameID
        self.ordinal = ordinal
        self.presentationMS = presentationMS
    }
}

public struct RetentionReport: Sendable, Equatable {
    public var frames = 0
    public var segments = 0
    public var chunks = 0
    public var digests = 0
}
