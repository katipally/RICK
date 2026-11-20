import CoreGraphics
import Foundation

/// One event of a pointer gesture, as data, so the order and fields of a gesture can be checked without posting anything.
struct PointerStep: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case move, down, up, drag }
    var kind: Kind
    /// Screen points, top-left origin.
    var point: CGPoint
    var clickState: Int64
    /// 0 is the left button, 1 the right.
    var button: Int64 = 0
    var delayAfter: Duration = .zero
}

enum PointerPlans {
    static let maxClickPairs = 3

    /// The real pointer's clicks, with the pointer already on `point`: each press is held for its own time and the next press follows its gap. O(count).
    static func realClick(at point: CGPoint, count: Int, timing: ClickTiming, button: Int64 = 0) -> [PointerStep] {
        let pairs = min(max(count, 1), maxClickPairs, timing.holds.count)
        return (0..<pairs).flatMap { index in
            [PointerStep(kind: .down, point: point, clickState: Int64(index + 1), button: button, delayAfter: timing.holds[index]),
             PointerStep(kind: .up, point: point, clickState: Int64(index + 1), button: button, delayAfter: index + 1 < pairs ? timing.gaps[index] : .zero)]
        }
    }

    /// Wheel lines per notch on each axis. macOS reveals content above on a positive vertical delta and to the left on a positive horizontal
    /// one, so down and right are negative.
    static func wheel(direction: String, page: Bool) -> (vertical: Int32, horizontal: Int32)? {
        let lines = page ? pageLines : 1
        switch direction {
        case "down": return (-lines, 0)
        case "up": return (lines, 0)
        case "right": return (0, -lines)
        case "left": return (0, lines)
        default: return nil
        }
    }

    /// A page notch is a screenful-ish chunk, in wheel lines.
    static let pageLines: Int32 = 5
    static let wheelGap = Duration.milliseconds(30)
    static let maxNotches = 50
}

/// A window's live screen frame set against the screenshot pixels a model measured on. Pixel calls are refused unless the two describe one frame,
/// because reading window-local pixels as screen coordinates acts on whatever sits behind the window.
struct PixelFrame: Equatable, Sendable {
    /// Allowed difference between the capture's window size and the window now, in points: rounding, not a resize.
    static let sizeTolerance: CGFloat = 1.5

    enum Failure: Error, Equatable, Sendable {
        case resized(captured: CGSize, now: CGSize)
        case degenerate
    }

    let bounds: CGRect
    let pixelSize: CGSize

    /// `captured` is the window's bounds when the screenshot was taken; only its size is compared, so a window that moved still works.
    init(live bounds: CGRect, capture pixelSize: CGSize, captured: CGRect) throws {
        guard bounds.width > 0, bounds.height > 0, pixelSize.width > 0, pixelSize.height > 0 else { throw Failure.degenerate }
        guard abs(bounds.width - captured.width) <= Self.sizeTolerance, abs(bounds.height - captured.height) <= Self.sizeTolerance else {
            throw Failure.resized(captured: captured.size, now: bounds.size)
        }
        self.bounds = bounds; self.pixelSize = pixelSize
    }

    /// Screenshot pixels (top-left origin) to screen points.
    func screenPoint(x: Double, y: Double) -> CGPoint {
        Self.screenRect(CGRect(x: x, y: y, width: 0, height: 0), capture: pixelSize, window: bounds).origin
    }

    /// The one map between a window capture's pixels and global screen points. A capture holds the window's frame and nothing else, so each axis is linear: points per pixel is
    /// the frame over the image, whatever density the display the window is on has. No display scale enters, and a window across two displays maps the same as one on either.
    /// Window frames and event locations are both global points with the origin at the top left of the main display, so the result is what an event is posted at.
    static func screenRect(_ pixels: CGRect, capture: CGSize, window: CGRect) -> CGRect {
        let scaleX = window.width / capture.width, scaleY = window.height / capture.height
        return CGRect(x: window.minX + pixels.minX * scaleX, y: window.minY + pixels.minY * scaleY, width: pixels.width * scaleX, height: pixels.height * scaleY)
    }

    /// The inverse of `screenRect`.
    static func pixelRect(_ screen: CGRect, capture: CGSize, window: CGRect) -> CGRect {
        let scaleX = capture.width / window.width, scaleY = capture.height / window.height
        return CGRect(x: (screen.minX - window.minX) * scaleX, y: (screen.minY - window.minY) * scaleY, width: screen.width * scaleX, height: screen.height * scaleY)
    }

    func contains(_ point: CGPoint) -> Bool { bounds.contains(point) }
}
