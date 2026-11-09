import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCaptureError: Error, Sendable {
    /// `windows` means the window list could not be read, so nothing can be told apart from what must stay out of the frame.
    case permission, noDisplay, noImage, windows
    /// The image could not be encoded or written to the file asked for.
    case encode
}

/// Display captures for Time Travel. Rick's own windows, `SensitiveAppList` matches, the apps the caller names and the windows `hidesWindow`
/// picks (given a window's owner bundle ID and title) are cut out of the pixels, so nothing downstream, OCR included, ever sees them.
public enum ScreenCapture {
    /// Longest side of a probe image. The 32 by 32 signature needs far less; this keeps thin text lines from vanishing in the scale.
    private static let probeEdge = 256
    /// HEIC lossy quality for a still when the caller names none: text stays legible at roughly a tenth of the size of PNG.
    static let stillQuality = 0.6

    /// Captures `display` and returns the image. With `fileURL`, the image is also encoded there as HEIC. `maxEdge` caps the longer
    /// side in pixels; 0 keeps the display's native size. `quality` is the HEIC lossy quality, 0 to 1. `extraExcluded` holds bundle IDs on top of the built-in sensitive apps.
    public static func still(display: CGDirectDisplayID, extraExcluded: [String], hidesWindow: (_ bundleID: String, _ title: String?) -> Bool, maxEdge: Int, quality: Double,
                             savingTo fileURL: URL? = nil) async throws -> CGImage {
        let (filter, size) = try await target(display, extraExcluded: extraExcluded, hidesWindow: hidesWindow, maxEdge: maxEdge)
        let config = SCScreenshotConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = true
        config.dynamicRange = .sdr
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw ScreenCaptureError.noImage }
        if let fileURL { try writeHEIC(image, to: fileURL, quality: quality) }
        return image
    }

    /// Encodes `image` as HEIC at `url` through a temporary file beside it, so a reader never sees half a still.
    static func writeHEIC(_ image: CGImage, to url: URL, quality: Double = stillQuality) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.heic.identifier as CFString, 1, nil) else { throw ScreenCaptureError.encode }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ScreenCaptureError.encode }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
    }

    /// A small copy of `display` boiled down to a signature, for telling whether the screen changed since the last probe.
    /// `screenGranted` is true when the caller has just found Screen Recording granted, which spares the check here.
    public static func probe(display: CGDirectDisplayID, extraExcluded: [String], hidesWindow: (_ bundleID: String, _ title: String?) -> Bool, screenGranted: Bool = false) async throws -> PixelSignature {
        let (filter, size) = try await target(display, extraExcluded: extraExcluded, hidesWindow: hidesWindow, maxEdge: probeEdge, screenGranted: screenGranted)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let signature = PixelSignature(image) else { throw ScreenCaptureError.noImage }
        return signature
    }

    /// Fails closed: when the window list cannot be read, there is no filter and so no frame.
    private static func target(_ id: CGDirectDisplayID, extraExcluded: [String], hidesWindow: (String, String?) -> Bool, maxEdge: Int, screenGranted: Bool = false) async throws -> (SCContentFilter, CGSize) {
        guard screenGranted || CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permission }
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch let error as SCStreamError where error.code == .userDeclined { throw ScreenCaptureError.permission }
        catch { throw ScreenCaptureError.windows }
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw ScreenCaptureError.noDisplay }
        let own = ProcessInfo.processInfo.processIdentifier, list = SensitiveAppList(extra: extraExcluded)
        // The init that excludes apps cannot also exclude single windows, so the windows of hidden apps are listed too. O(windows).
        let hidden = content.windows.filter { window in
            let app = window.owningApplication
            return app?.processID == own || app.map { list.covers(bundleID: $0.bundleIdentifier, name: $0.applicationName) } == true
                || app.map { list.hidesWindow(bundleID: $0.bundleIdentifier, title: window.title) } == true || hidesWindow(app?.bundleIdentifier ?? "", window.title)
        }
        let filter = SCContentFilter(display: display, excludingWindows: hidden)
        let scale = CGFloat(filter.pointPixelScale)
        return (filter, WindowCapture.fit(CGSize(width: display.frame.width * scale, height: display.frame.height * scale), maxEdge: maxEdge))
    }
}
