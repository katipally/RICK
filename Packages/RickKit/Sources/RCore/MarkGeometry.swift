import CoreGraphics
import Foundation

/// Where Rick's mark puts its dots, in a 100 by 100 design square (origin top left, y down), so SwiftUI, AppKit and the
/// desktop overlay all draw one shape. Six hand-drawn blobs 60 degrees apart on a ring, the first on top.
public enum MarkGeometry {
    public struct Dot: Sendable {
        public let x: Double, y: Double, radius: Double
        public let variant: Int
    }

    public static let side = 100.0
    /// The width the resting ring takes up, for drawing it alone with no room for a glow.
    public static let restSpan = 62.0
    public static let ringRadius = 24.0
    public static let dotRadius = 6.7

    /// Clockwise from twelve o'clock.
    public static let dots: [Dot] = (0 ..< 6).map { index in
        let angle = -Double.pi / 2 + Double(index) * Double.pi / 3
        return Dot(x: 50 + ringRadius * cos(angle), y: 50 + ringRadius * sin(angle), radius: dotRadius, variant: index)
    }

    /// A blob of radius 1 around the origin, leaning a little by `variant` so the dots keep their hand-drawn look. Scale it by a dot's radius, then move it.
    /// `reach` pulls the two halves apart by that many radii, with straight sides between, so the blob becomes a capsule that keeps its rounded ends.
    public static func outline(variant: Int, reach: Double = 0) -> CGPath {
        let lean = Double(variant % 3 - 1) * 0.045
        func upper(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y - reach) }
        func lower(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y + reach) }
        let path = CGMutablePath()
        path.move(to: upper(-1, -0.08))
        path.addQuadCurve(to: upper(0.12, -1), control: upper(-0.72, -1.04 - lean))
        path.addQuadCurve(to: upper(1.02, 0.2), control: upper(1.02 + lean, -0.64))
        path.addLine(to: lower(1.02, 0.2))
        path.addQuadCurve(to: lower(-0.14, 0.98), control: lower(0.58, 1.04))
        path.addQuadCurve(to: lower(-1, -0.08), control: lower(-1.06, 0.6 + lean))
        path.closeSubpath()
        return path
    }
}
