import CoreGraphics
import Foundation
import ImageIO
import RChat
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A screenshot of one window, as PNG, with the pixel size the model's `x` and `y` are in.
struct WindowShot: Sendable {
    let png: Data
    let pixelSize: CGSize
}

enum WindowCapture {
    /// Longest side of a screenshot, in pixels. Larger images cost the model more than they tell it.
    static let defaultMaxEdge = 1568
    /// Rick decodes at most this many bytes of a screenshot, so a noisy one is shrunk until it fits.
    static let maxBytes = 6_000_000
    private static let shrinkStep = 0.7
    private static let smallestEdge = 256

    /// Captures through ScreenCaptureKit's desktop-independent window filter, so the pixels are the window's own: other windows in front of it,
    /// or a window on another Space, do not change them. `maxEdge` nil means the default; 0 means native resolution.
    /// Refuses windows of password managers and the sign-in screen, as Rick's screen reader does.
    static func capture(windowID: Int, maxEdge: Int?) async throws -> WindowShot {
        guard CGPreflightScreenCaptureAccess() else { throw SoftFailure(ComputerPermissions.screenRecordingMessage) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let window = content.windows.first(where: { Int($0.windowID) == windowID }) else {
            throw SoftFailure("ScreenCaptureKit does not list window \(windowID).")
        }
        guard !MacScreenContextReader.sensitiveApps.contains(window.owningApplication?.bundleIdentifier.lowercased() ?? "") else {
            throw SoftFailure("Rick does not capture password managers or the sign-in screen.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let native = CGSize(width: window.frame.width * CGFloat(filter.pointPixelScale), height: window.frame.height * CGFloat(filter.pointPixelScale))
        let size = fit(native, maxEdge: maxEdge ?? defaultMaxEdge)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = false
        // Without it the image includes the window's drop shadow, so its pixels would not map linearly onto the window's frame.
        config.ignoreShadowsSingleWindow = true
        var image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        while true {
            guard let png = encode(image) else { throw SoftFailure("The screenshot could not be encoded.") }
            if png.count <= maxBytes || min(image.width, image.height) <= smallestEdge {
                return WindowShot(png: png, pixelSize: CGSize(width: image.width, height: image.height))
            }
            image = ImageBudget.downscale(image, maxPixels: Int(Double(image.width * image.height) * shrinkStep * shrinkStep))
        }
    }

    /// `size` scaled down so its longer side is at most `maxEdge`; 0 or a smaller image keeps it. Never below one pixel.
    static func fit(_ size: CGSize, maxEdge: Int) -> CGSize {
        let edge = max(size.width, size.height)
        let scale = maxEdge > 0 && edge > CGFloat(maxEdge) ? CGFloat(maxEdge) / edge : 1
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
