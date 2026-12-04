import AppKit
import CoreMedia
import RChat
import ScreenCaptureKit
import os

/// A live ScreenCaptureKit feed of one display or one task window, for the iPhone's video view. Frames are NV12 and reach `onFrame` on a private serial queue.
/// It does not check Screen Recording: its owner asks `ScreenView.refusal` each second and stops the stream. A display feed leaves Rick's own windows out.
@MainActor
public final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate {
    public enum Source: Sendable { case display(near: TaskControl.Target?), window(TaskControl.Target) }

    private static let resizePoll = Duration.milliseconds(500)

    private let source: Source
    private let displayID: CGDirectDisplayID?
    private let queue = DispatchQueue(label: "com.katipally.rick.screen-stream", qos: .userInteractive)
    nonisolated private let onFrame: @Sendable (CVPixelBuffer) -> Void
    nonisolated private let ended = OSAllocatedUnfairLock(initialState: false)
    private let filter: SCContentFilter
    private var stream: SCStream?
    private var longest: Int
    private var fps: Double
    private var output = (width: 0, height: 0)
    private var resizing: Task<Void, Never>?

    private init(_ source: Source, _ filter: SCContentFilter, displayID: CGDirectDisplayID?, longest: Int, fps: Double, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void) {
        (self.source, self.filter, self.displayID, self.longest, self.fps, self.onFrame) = (source, filter, displayID, longest, fps, onFrame)
        super.init()
    }

    /// False once ScreenCaptureKit has ended the stream by itself (a display unplugged, a permission pulled).
    nonisolated public var isLive: Bool { !ended.withLock { $0 } }

    /// The captured area in Mac global points, top left origin, read now: the window's frame for a window, the display's bounds for a display. Nil once the window has closed.
    public var contentRect: CGRect? {
        switch source {
        case .display: displayID.map { CGDisplayBounds($0) }
        case .window(let target): WindowCatalog.window(id: target.windowID)?.bounds
        }
    }

    /// Starts the feed at the given longest side (pixels) and frame rate. Throws a `ScreenView.Refusal` when the window is gone, or ScreenCaptureKit's own error.
    public static func start(_ source: Source, longestSide: Int, fps: Double, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void) async throws -> ScreenStream {
        let found: (filter: SCContentFilter, displayID: CGDirectDisplayID?)
        switch source {
        case .display(let near):
            let content = try await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: true)
            guard let display = ScreenView.nearest(to: near, in: content) else { throw SoftFailure("No display is available to capture.") }
            found = (ScreenView.filter(for: display, in: content), display.displayID)
        case .window(let target):
            let content = try await ScreenshotTimeout.content(excludingDesktopWindows: true, onScreenWindowsOnly: false)
            guard let window = content.windows.first(where: { $0.windowID == CGWindowID(target.windowID) }) else { throw ScreenView.Refusal.gone }
            found = (SCContentFilter(desktopIndependentWindow: window), nil)
        }
        let feed = ScreenStream(source, found.filter, displayID: found.displayID, longest: longestSide, fps: fps, onFrame: onFrame)
        try await feed.begin()
        return feed
    }

    /// Applies a new longest side and frame rate, and returns the pixel size frames now have. Frames already in flight may still have the old size.
    @discardableResult
    public func reconfigure(longestSide: Int, fps: Double) async throws -> (width: Int, height: Int) {
        let (configuration, size) = try configuration(longestSide: longestSide, fps: fps)
        try await stream?.updateConfiguration(configuration)
        (longest, self.fps, output) = (longestSide, fps, size)
        return size
    }

    public func stop() async {
        resizing?.cancel()
        ended.withLock { $0 = true }
        try? await stream?.stopCapture()
        stream = nil
    }

    /// The even pixel size that fits `source` pixels within `longestSide` on the longer side, never above the source. H.264 hardware encoders need even sides.
    public nonisolated static func outputSize(source: CGSize, longestSide: Int) -> (width: Int, height: Int) {
        let scale = min(1, CGFloat(longestSide) / max(source.width, source.height, 1))
        let even = { (side: CGFloat) in max(2, Int(side * scale) / 2 * 2) }
        return (even(source.width), even(source.height))
    }

    private func targetSize(longestSide: Int) throws -> (width: Int, height: Int) {
        guard let rect = contentRect, rect.width >= 1, rect.height >= 1 else { throw ScreenView.Refusal.gone }
        let scale = CGFloat(filter.pointPixelScale)
        return Self.outputSize(source: CGSize(width: rect.width * scale, height: rect.height * scale), longestSide: longestSide)
    }

    private func configuration(longestSide: Int, fps: Double) throws -> (SCStreamConfiguration, (width: Int, height: Int)) {
        let size = try targetSize(longestSide: longestSide)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = true
        configuration.queueDepth = 3
        configuration.ignoreShadowsSingleWindow = true
        return (configuration, size)
    }

    private func begin() async throws {
        let (configuration, size) = try configuration(longestSide: longest, fps: fps)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        (self.stream, output) = (stream, size)
        resizing = Task { await watchSize() }
    }

    /// ScreenCaptureKit scales the content to the configured size, so a resized window would stretch until the size is reconfigured. The window server is asked twice a second, O(windows).
    private func watchSize() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.resizePoll)
            if let size = try? targetSize(longestSide: longest), size != output { _ = try? await reconfigure(longestSide: longest, fps: fps) }
        }
    }

    nonisolated public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete,
              let pixels = sample.imageBuffer else { return }
        onFrame(pixels)
    }

    nonisolated public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        ended.withLock { $0 = true }
    }
}
