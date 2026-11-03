import Foundation

/// Where Rick's mark puts its dots, as ratios of the square it is drawn in (origin top left, y down), so SwiftUI, AppKit and the
/// desktop overlay all draw one shape. Six dots 60 degrees apart on a ring: the accent dot sits on top and the rest taper away from it to the bottom.
public enum MarkGeometry {
    public struct Dot: Sendable {
        public let x: Double, y: Double, radius: Double
        public let isAccent: Bool
    }

    private static let ringRadius = 0.335
    private static let dotRadius = 0.085
    private static let scales = [1.40, 0.95, 0.78, 0.70, 0.78, 0.95]

    /// Clockwise from twelve o'clock; the first is the accent dot.
    public static let dots: [Dot] = scales.enumerated().map { index, scale in
        let angle = 2 * Double.pi * Double(index) / Double(scales.count)
        return Dot(x: 0.5 + ringRadius * sin(angle), y: 0.5 - ringRadius * cos(angle), radius: dotRadius * scale, isAccent: index == 0)
    }
}
