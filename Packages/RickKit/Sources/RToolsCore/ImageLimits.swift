import CoreGraphics

/// What an attached picture is cut to before the model sees it. Bounds token use and latency on every device.
public enum ImageLimits {
    public static let maxDimension = 1568
    public static let jpegQuality: CGFloat = 0.7
    public static let maxBytes = 20_000_000
}
