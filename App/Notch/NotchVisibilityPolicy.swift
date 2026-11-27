import CoreGraphics
import Foundation
import RHome

/// Where a closed notch rests on a display, and which displays show one. Bounds use Quartz desktop coordinates (points, top-left origin).
enum NotchVisibilityPolicy {
    static let compactHandleSize = CGSize(width: 48, height: 6)
    /// A menu bar is over 20 points tall; a strip shorter than this is the sliver an auto-hidden one leaves, which no notch fits in.
    static let minMenuBarStrip: CGFloat = 8

    struct Window {
        var bounds: CGRect
        var layer: Int
        var ownerPID: Int32
        var alpha: Double
    }

    static func quartzFrame(_ frame: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenTop - frame.maxY,
               width: frame.width, height: frame.height)
    }

    /// A display with a camera notch always rests on it. Any other rests as the compact handle when it has no menu bar strip to sit in
    /// (an auto-hidden menu bar, a display the menu bar is not on, a fullscreen Space), or when fullscreen content covers it edge to edge.
    /// `menuBarStrip` is how far the display's visible frame stops below its top.
    static func shouldCompact(hasPhysicalNotch: Bool, menuBarStrip: CGFloat, hasFullscreenPresentation: Bool,
                              screenFrame: CGRect, windows: [Window], ownPID: Int32) -> Bool {
        guard !hasPhysicalNotch, !screenFrame.isEmpty else { return false }
        if menuBarStrip < minMenuBarStrip { return true }
        guard hasFullscreenPresentation else { return false }
        let tolerance: CGFloat = 2
        // Fullscreen content reaches both vertical edges. Maximized desktop
        // windows normally stop at the menu bar and/or Dock and don't qualify.
        // Merge horizontal spans to also support native split fullscreen layouts.
        let spans = windows.filter { window in
            window.ownerPID != ownPID && window.layer == 0 && window.alpha > 0
                && abs(window.bounds.minY - screenFrame.minY) <= tolerance
                && abs(window.bounds.maxY - screenFrame.maxY) <= tolerance
                && window.bounds.minX >= screenFrame.minX - tolerance
                && window.bounds.maxX <= screenFrame.maxX + tolerance
                && window.bounds.intersects(screenFrame)
        }.map(\.bounds).sorted { $0.minX < $1.minX }
        var coveredUntil = screenFrame.minX
        for span in spans {
            guard span.minX <= coveredUntil + tolerance else { return false }
            coveredUntil = max(coveredUntil, span.maxX)
            if coveredUntil >= screenFrame.maxX - tolerance { return true }
        }
        return false
    }

    /// Whether `display` shows a notch. `notched` are the displays with a camera notch, `main` the one the menu bar belongs to, and `active` the one holding the front window, nil when unknown.
    static func shows(_ display: CGDirectDisplayID, choice: NotchDisplays, notched: Set<CGDirectDisplayID>, main: CGDirectDisplayID, active: CGDirectDisplayID?) -> Bool {
        switch choice {
        case .all: true
        case .notchOrMain: notched.isEmpty ? display == main : notched.contains(display)
        case .active: display == (active ?? main)
        }
    }
}

extension NotchDisplays {
    var title: String {
        switch self {
        case .all: String(localized: "All displays")
        case .notchOrMain: String(localized: "Notched display")
        case .active: String(localized: "Active display")
        }
    }
}
