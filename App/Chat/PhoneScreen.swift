import CoreImage
import Foundation
import REngine
import RLink
import ScreenCaptureKit

/// The main display as small JPEG stills for a phone that turned the screen on. It starts only on that request, and `access` never prompts: Screen Recording is granted in System Settings.
final class PhoneScreen: NSObject, ScreenSource, SCStreamOutput, @unchecked Sendable {
    private struct Running { var stream: SCStream?; var emit: (@Sendable (ScreenFrame) -> Void)? }
    private let running = NSLock()
    private var state = Running()
    private let context = CIContext()
    /// A phone shows this at a fraction of the Mac's size, so a long edge of 1280 at 4 frames a second is plenty.
    private static let longEdge = 1280.0, interval = CMTime(value: 1, timescale: 4)

    func access() -> Bool { CGPreflightScreenCaptureAccess() }

    func start(_ onFrame: @escaping @Sendable (ScreenFrame) -> Void) async throws {
        guard let display = try await SCShareableContent.current.displays.first else { throw EngineError(.unavailable, "This Mac has no display to share.") }
        let scale = min(1, Self.longEdge / Double(max(display.width, display.height)))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(Double(display.width) * scale))
        configuration.height = max(1, Int(Double(display.height) * scale))
        configuration.minimumFrameInterval = Self.interval
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .utility))
        running.withLock { state = Running(stream: stream, emit: onFrame) }
        try await stream.startCapture()
    }

    func stop() async {
        let stream = running.withLock { () -> SCStream? in defer { state = Running() }; return state.stream }
        try? await stream?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buffer.imageBuffer, let emit = running.withLock({ state.emit }) else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: image, colorSpace: space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.5]) else { return }
        emit(ScreenFrame(jpeg: jpeg, width: Int(image.extent.width), height: Int(image.extent.height)))
    }
}
