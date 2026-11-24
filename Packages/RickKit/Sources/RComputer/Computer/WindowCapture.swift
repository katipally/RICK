import CoreGraphics
import Foundation
import AppKit
import ImageIO
import RChat
import ScreenCaptureKit
import UniformTypeIdentifiers
import os

/// The ids of the displays that are on, in one place for every caller that needs them. O(displays).
enum ActiveDisplays {
    static func ids() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: max(Int(count), 1))
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Their bounds in global points; the main display's when none is listed.
    static func bounds() -> [CGRect] {
        let ids = ids()
        return ids.isEmpty ? [CGDisplayBounds(CGMainDisplayID())] : ids.map(CGDisplayBounds)
    }
}

extension SCStreamConfiguration {
    /// One still frame of `width` x `height` pixels without the cursor, which is what every capture of Rick's wants. `windowOnly` also leaves out the window's drop shadow, which
    /// would otherwise take up pixels that do not map linearly onto the window's frame.
    static func still(width: Int, height: Int, sourceRect: CGRect? = nil, windowOnly: Bool = false) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        if let sourceRect { configuration.sourceRect = sourceRect }
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        if windowOnly { configuration.ignoreShadowsSingleWindow = true }
        return configuration
    }
}

enum WindowCapture {
    /// Most pixels a capture may hold, so a decode of an encoded image cannot be asked for more memory than a capture is allowed.
    static let maxCapturePixels = 16_000_000

    /// An error ScreenCaptureKit raised, as the line the model is told: a raw one names a permission or an internal code. Cancellation and Rick's own refusals pass through.
    static func softened(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is SoftFailure: error
        default: SoftFailure(CGPreflightScreenCaptureAccess() ? "The window could not be captured; it may have closed, moved or gone to sleep. Observe again." : ComputerPermissions.screenRecordingMessage)
        }
    }

    /// Whether the encoded image's own header says it is within `maxCapturePixels`, so a decode cannot be asked for more memory than a capture is allowed.
    static func fits(_ source: CGImageSource) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return false }
        return width > 0 && height > 0 && width * height <= maxCapturePixels
    }

    /// `size` scaled down so it holds at most `maxCapturePixels`.
    static func capped(_ size: CGSize) -> CGSize {
        let fitted = ImageBudget.fit(width: max(1, Int(size.width)), height: max(1, Int(size.height)), maxPixels: maxCapturePixels)
        return CGSize(width: fitted.width, height: fitted.height)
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
