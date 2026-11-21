import CoreGraphics

/// Screen math for the Board. Quartz points have a top-left origin on the primary display;
/// AppKit's have a bottom-left origin. Other displays can sit at negative coordinates in both.
enum OverlayGeometry {
    static func cocoaPoint(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: primaryHeight - point.y) }

    /// The point itself when a display holds it, otherwise the nearest point on the nearest display.
    static func clamped(_ point: CGPoint, to screens: [CGRect]) -> CGPoint {
        guard !screens.contains(where: { $0.contains(point) }) else { return point }
        func nearest(_ rect: CGRect) -> CGPoint {
            CGPoint(x: min(max(point.x, rect.minX), rect.maxX - 1), y: min(max(point.y, rect.minY), rect.maxY - 1))
        }
        return screens.map(nearest).min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }
}
