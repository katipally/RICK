import CoreGraphics
import Foundation
import AppKit
import ImageIO
import RChat
import ScreenCaptureKit
import UniformTypeIdentifiers
import os

/// A screenshot of one window, as PNG, with the pixel size the model's `x` and `y` are in.
struct WindowShot: Sendable {
    let png: Data
    let pixelSize: CGSize
    /// The window's frame in points that the capture was sized from. Nil for a shot of unknown origin, which is never checked against a frame.
    var frame: CGRect?
    /// The image the PNG was encoded from.
    var image: CGImage?

    /// Whether a window that is `bounds` now is the size this was captured at, so its pixels map onto the frame linearly. A point of slack covers rounding between the two lists.
    func matches(_ bounds: CGRect) -> Bool {
        frame.map { abs($0.width - bounds.width) <= WindowCapture.frameTolerance && abs($0.height - bounds.height) <= WindowCapture.frameTolerance } ?? true
    }
}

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

/// Screenshots that were just taken in this process, by capture id. The reader of the reply takes its image from here, so it does not decode the PNG that was encoded from it a moment before.
/// A reply nobody here reads leaves its image behind, so only the newest `capacity` are kept.
enum LocalShots {
    static let capacity = 2
    private static let held = OSAllocatedUnfairLock(initialState: [(id: String, image: CGImage)]())

    static func put(_ id: String, _ image: CGImage) {
        held.withLock { shots in
            shots.append((id, image))
            if shots.count > capacity { shots.removeFirst() }
        }
    }

    static func take(_ id: String) -> CGImage? {
        held.withLock { shots in shots.firstIndex { $0.id == id }.map { shots.remove(at: $0).image } }
    }
}

enum WindowCapture {
    /// Longest side of a screenshot, in pixels. Larger images cost the model more than they tell it.
    static let defaultMaxEdge = 1568
    /// Rick decodes at most this many bytes of a screenshot, so a noisy one is shrunk until it fits.
    static let maxBytes = 6_000_000
    /// Most pixels SCK is asked for, even at native resolution: a huge window would otherwise be rendered in full before the PNG shrink loop.
    static let maxCapturePixels = 16_000_000
    /// The most bytes of an encoded screenshot Rick decodes: a PNG is never more than the 4 bytes a pixel of the raw image takes, so a window within `maxCapturePixels` always fits, noisy photos included.
    static let maxDecodedBytes = maxCapturePixels * 4
    /// Points a window's size may differ between the list a capture was sized from and the list read after it before the capture counts as taken during a resize.
    static let frameTolerance: CGFloat = 1
    private static let smallestEdge = 256
    /// PNG size follows pixel count, so one shrink aims a little under the budget instead of stepping down and encoding again each time.
    private static let shrinkMargin = 0.85

    /// Captures through ScreenCaptureKit's desktop-independent window filter, so the pixels are the window's own: other windows in front of it,
    /// or a window on another Space, do not change them. `maxEdge` nil means the default; 0 means native resolution.
    /// Refuses windows of sensitive apps and the sign-in screen, as Rick's screen reader does.
    static func capture(windowID: Int, maxEdge: Int?) async throws -> WindowShot {
        guard CGPreflightScreenCaptureAccess() else { throw SoftFailure(ComputerPermissions.screenRecordingMessage) }
        do { return try await shoot(windowID: windowID, maxEdge: maxEdge) }
        catch { throw softened(error) }
    }

    /// An error ScreenCaptureKit raised, as the line the model is told: a raw one names a permission or an internal code. Cancellation and Rick's own refusals pass through.
    static func softened(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is SoftFailure: error
        default: SoftFailure(CGPreflightScreenCaptureAccess() ? "The window could not be captured; it may have closed, moved or gone to sleep. Observe again." : ComputerPermissions.screenRecordingMessage)
        }
    }

    private static func shoot(windowID: Int, maxEdge: Int?) async throws -> WindowShot {
        // The on-screen list is a fraction of the full one and holds nearly every window a look asks for; only a hidden or other-Space window needs the full list.
        var listed = try await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true).windows.first(where: { Int($0.windowID) == windowID })
        if listed == nil { listed = try await ScreenshotTimeout.content(excludingDesktopWindows: false, onScreenWindowsOnly: false).windows.first(where: { Int($0.windowID) == windowID }) }
        try Task.checkCancellation()
        guard let window = listed else {
            if let shot = try hardware(windowID: windowID, maxEdge: maxEdge) { return shot }
            throw SoftFailure("ScreenCaptureKit does not list window \(windowID).")
        }
        guard window.frame.width >= 1, window.frame.height >= 1 else { throw SoftFailure("Window \(windowID) has no size, so it is closed, closing or minimized. Look again for its current windows.") }
        let owner = window.owningApplication
        guard owner?.processID != ProcessInfo.processInfo.processIdentifier else { throw SoftFailure("Rick does not capture its own windows.") }
        guard !SensitiveApps.covers(bundleID: owner?.bundleIdentifier ?? "", name: owner?.applicationName ?? ""),
              !SensitiveApps.hidesWindow(bundleID: owner?.bundleIdentifier ?? "", title: window.title) else {
            throw SoftFailure("Rick does not capture sensitive apps such as password managers, banks or the sign-in screen.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let native = CGSize(width: window.frame.width * CGFloat(filter.pointPixelScale), height: window.frame.height * CGFloat(filter.pointPixelScale))
        let size = capped(fit(native, maxEdge: maxEdge ?? defaultMaxEdge))
        let config = SCStreamConfiguration.still(width: Int(size.width), height: Int(size.height), windowOnly: true)
        let image: CGImage
        do { image = try await ScreenshotTimeout.captureImage(filter, config) }
        catch is CancellationError { throw CancellationError() }
        catch {
            if let shot = try hardware(windowID: windowID, maxEdge: maxEdge) { return shot }
            throw error
        }
        try Task.checkCancellation()
        return try ComputerPhase.timed("computer.capture.encode") { try encoded(image, frame: window.frame) }
    }

    /// SkyLight's own capture, for a window ScreenCaptureKit does not list or cannot capture, as one on another Space. Read-only: nothing is switched, ordered or activated. Nil when the
    /// SPI is missing or returns no image; the same sensitive-app refusals as the other route.
    private static func hardware(windowID: Int, maxEdge: Int?) throws -> WindowShot? {
        guard let record = WindowCatalog.window(id: windowID), record.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let bundle = NSRunningApplication(processIdentifier: record.pid)?.bundleIdentifier ?? ""
        guard !SensitiveApps.covers(bundleID: bundle, name: record.appName), !SensitiveApps.hidesWindow(bundleID: bundle, title: record.title) else {
            throw SoftFailure("Rick does not capture sensitive apps such as password managers, banks or the sign-in screen.")
        }
        guard var image = SkyLightSymbols.system.captureWindow(UInt32(windowID)) else { return nil }
        guard holdsFrame(width: image.width, height: image.height, frame: record.bounds) else {
            throw SoftFailure("The window's image is not the size of its frame (it holds more than the window), so pixels aimed on it would land off target. Bring the window to this Space and look again.")
        }
        let wanted = capped(fit(CGSize(width: image.width, height: image.height), maxEdge: maxEdge ?? defaultMaxEdge))
        if Int(wanted.width) < image.width { image = ImageBudget.downscale(image, maxPixels: Int(wanted.width * wanted.height)) }
        return try encoded(image, frame: record.bounds)
    }

    /// Whether an image of `width` x `height` pixels can be the window's frame alone, so its pixels map linearly onto it: the frame's aspect ratio, to a pixel of rounding. An image that also holds the window's
    /// shadow is wider and taller than the frame by the same margin, which changes the ratio.
    static func holdsFrame(width: Int, height: Int, frame: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0, width > 0 else { return false }
        let scale = Double(width) / Double(frame.width)
        // The floor of 2 px covers rounding of the image's two sides on a 1x display, where `scale * frameTolerance` is only 1. Unmeasured.
        return abs(Double(height) - Double(frame.height) * scale) <= max(2, scale * Double(frameTolerance))
    }

    /// The PNG of `image`, shrunk until it is within `maxBytes`.
    private static func encoded(_ image: CGImage, frame: CGRect) throws -> WindowShot {
        var image = image
        while true {
            guard let png = encode(image) else { throw SoftFailure("The screenshot could not be encoded.") }
            if png.count <= maxBytes || min(image.width, image.height) <= smallestEdge {
                return WindowShot(png: png, pixelSize: CGSize(width: image.width, height: image.height), frame: frame, image: image)
            }
            image = ImageBudget.downscale(image, maxPixels: Int(Double(image.width * image.height) * Double(maxBytes) / Double(png.count) * shrinkMargin))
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
