import Foundation

/// Something worth Rick's attention that the screen showed. The same type carries the on-device model's finds and the deterministic stuck signal.
public struct DigestItem: Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case person, project, deadline, promise, openLoop, error, other
    }

    /// Stable for the same find, so a consumer can dedupe: a digest item's id is a hash of its hour, kind and text, a stuck signal's of its app, error and first sighting.
    public let id: String
    public var kind: Kind
    public var text: String
    /// Words from the redacted screen text that the item rests on, checked to appear in it.
    public var quote: String
    /// 0 to 1.
    public var confidence: Double
    public var due: Date?
    /// The segment the quote was found in, and the first frame of it that held the quote. Nil when retention removed that frame.
    public var segmentID: Int64
    public var frameID: Int64?
    public var bundleID: String
    public var appName: String
    /// When the quote was on screen.
    public var time: Date
    /// How many times a stuck error was seen; nil for what the model found.
    public var count: Int?

    public init(id: String, kind: Kind, text: String, quote: String, confidence: Double, due: Date? = nil, segmentID: Int64, frameID: Int64?, bundleID: String, appName: String, time: Date, count: Int? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.quote = quote
        self.confidence = confidence
        self.due = due
        self.segmentID = segmentID
        self.frameID = frameID
        self.bundleID = bundleID
        self.appName = appName
        self.time = time
        self.count = count
    }
}

public struct DigestApp: Sendable, Equatable, Codable {
    public var bundleID: String
    public var name: String
    /// Seconds the app was on screen in the hour.
    public var seconds: Int
}

/// What an hour of screen time was about: the summary the on-device model wrote, the apps that held it, and the items found in it.
public struct ScreenDigest: Sendable, Equatable, Identifiable {
    public let id: Int64
    public var start: Date
    public var end: Date
    public var summary: String
    public var topics: [String]
    /// The apps with the most time, longest first.
    public var apps: [DigestApp]
    public var items: [DigestItem]
}
