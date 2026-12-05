import Foundation

/// The `LinkControl` kinds of the iPhone's "View screen". The phone sends start, renew and stop; the Mac sends frame and state.
public enum ViewKind {
    public static let start = "view.start"
    public static let renew = "view.renew"
    public static let stop = "view.stop"
    public static let frame = "view.frame"
    public static let state = "view.state"
}

/// `browser` is Rick's own browser on the Mac, sent as stills drawn from its web view.
public enum ViewTarget: String, Codable, Sendable { case display, task, browser }

/// `snapshot` is `ViewFrame` stills; `video` is `.media` frames, with snapshots as the fallback (`ViewStatus.videoUnavailable`).
public enum ViewMode: String, Codable, Sendable { case snapshot, video }

public struct ViewStart: Codable, Equatable, Sendable {
    public var target: ViewTarget
    public var maxDimension: Int
    public var fps: Double
    public var mode: ViewMode

    public init(target: ViewTarget, maxDimension: Int, fps: Double, mode: ViewMode = .snapshot) {
        (self.target, self.maxDimension, self.fps, self.mode) = (target, maxDimension, fps, mode)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        target = try values.decode(ViewTarget.self, forKey: .target)
        maxDimension = try values.decode(Int.self, forKey: .maxDimension)
        fps = try values.decode(Double.self, forKey: .fps)
        mode = try values.decodeIfPresent(ViewMode.self, forKey: .mode) ?? .snapshot
    }
}

/// Sent every 5 s while the phone is viewing; the Mac stops after 15 s without one.
public struct ViewRenew: Codable, Equatable, Sendable { public init() {} }

public struct ViewStop: Codable, Equatable, Sendable { public init() {} }

/// One still. `format` is `heic` or `jpeg`.
public struct ViewFrame: Codable, Equatable, Sendable {
    public var seq: Int
    public var width: Int
    public var height: Int
    public var format: String
    public var data: Data
    public var app: String?
    public var title: String?

    public init(seq: Int, width: Int, height: Int, format: String, data: Data, app: String? = nil, title: String? = nil) {
        (self.seq, self.width, self.height, self.format, self.data, self.app, self.title) = (seq, width, height, format, data, app, title)
    }
}

/// `videoUnavailable` is not terminal: the Mac sends snapshots instead and keeps the session. `locked` means nothing could be captured and the Mac keeps taking input,
/// so the phone can still unlock it.
public enum ViewStatus: String, Codable, Sendable {
    case streaming, noPermission, locked, noTask, stopped, videoUnavailable

    /// A status this build does not know, such as the `sensitive` an older Mac sends, reads as `locked`: no picture, and the phone stays connected.
    public init(from decoder: any Decoder) throws {
        self = ViewStatus(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .locked
    }
}

public struct ViewState: Codable, Equatable, Sendable {
    public var status: ViewStatus
    public var reason: String?

    public init(status: ViewStatus, reason: String? = nil) { (self.status, self.reason) = (status, reason) }
}
