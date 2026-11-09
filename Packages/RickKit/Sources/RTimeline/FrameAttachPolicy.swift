import Foundation
import RHome

/// Decides whether a stored frame's picture may be handed to a chat. It follows the capture's own rules as they stand now, so an app excluded after the frame was kept,
/// a private window, and a frame whose text had something masked (the pixels still show it) are all kept out.
public struct FrameAttachPolicy: Sendable, Equatable {
    private let gate: PrivacyGate

    public init(settings: RickSettings, ownBundleID: String?) {
        gate = PrivacyGate(excluded: settings.timelineExcludedApps, sensitive: settings.sensitiveApps, ownBundleID: ownBundleID)
    }

    public func allows(_ frame: TimelineFrame) -> Bool {
        shows(bundleID: frame.bundleID, app: frame.app, windowTitle: frame.windowTitle) && frame.text?.contains(Redactor.mask) != true
    }

    /// Whether the words stored for this app and window may be shown. Masked text is fine here, since the words already carry the mask.
    public func shows(bundleID: String, app: String, windowTitle: String) -> Bool {
        gate.checkApp(bundleID: bundleID, name: app) == .allow && gate.checkWindow(bundleID: bundleID, title: windowTitle, sensitivePane: false) == .allow
    }
}
