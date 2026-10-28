import Foundation
import CoreGraphics

/// Compact presentation is exclusive to external displays occupied by fullscreen
/// content. Bounds use Quartz desktop coordinates (points, top-left origin).
enum NotchVisibilityPolicy {
    static let compactHandleSize = CGSize(width: 48, height: 6)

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

    static func shouldCompact(isExternalDisplay: Bool, hasPhysicalNotch: Bool, hasFullscreenPresentation: Bool,
                              screenFrame: CGRect, windows: [Window], ownPID: Int32) -> Bool {
        guard isExternalDisplay, !hasPhysicalNotch, hasFullscreenPresentation,
              !screenFrame.isEmpty else { return false }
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
}
