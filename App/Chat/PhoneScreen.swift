import AppKit
import CoreImage
import Foundation
import REngine
import RLink
import ScreenCaptureKit
import SwiftUI

/// The main display as small JPEG stills for a phone that turned the screen on. It starts only on that request, and `access` never prompts: Screen Recording is granted in System Settings.
final class PhoneScreen: NSObject, ScreenSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct Running { var stream: SCStream?; var emit: (@Sendable (ScreenFrame) -> Void)?; var canTake: (@Sendable () -> Bool)?; var end: (@Sendable () -> Void)? }
    private let running = NSLock()
    private var state = Running()
    private let context = CIContext()
    /// A phone shows this at a fraction of the Mac's size, so a long edge of 1280 at 4 frames a second is plenty.
    private static let longEdge = 1280.0, interval = CMTime(value: 1, timescale: 4)

    func access() -> Bool { CGPreflightScreenCaptureAccess() }

    func start(_ onFrame: @escaping @Sendable (ScreenFrame) -> Void, canTake: @escaping @Sendable () -> Bool, onEnd: @escaping @Sendable () -> Void) async throws {
        guard let display = try await SCShareableContent.current.displays.first else { throw EngineError(.unavailable, "This Mac has no display to share.") }
        let scale = min(1, Self.longEdge / Double(max(display.width, display.height)))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(Double(display.width) * scale))
        configuration.height = max(1, Int(Double(display.height) * scale))
        configuration.minimumFrameInterval = Self.interval
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .utility))
        running.withLock { state = Running(stream: stream, emit: onFrame, canTake: canTake, end: onEnd) }
        try await stream.startCapture()
        // `stop` ran while the capture was starting: it found nothing to stop, so this one must not outlive it or show the badge.
        guard running.withLock({ state.stream === stream }) else { try? await stream.stopCapture(); return }
        await MainActor.run { ScreenSharingBadge.shared.show() }
    }

    func stop() async {
        let stream = running.withLock { () -> SCStream? in defer { state = Running() }; return state.stream }
        try? await stream?.stopCapture()
        await MainActor.run { ScreenSharingBadge.shared.hide() }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard let end = running.withLock({ state.stream === stream ? state.end : nil }) else { return }
        end()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buffer.imageBuffer, case let (emit?, canTake?) = running.withLock({ (state.emit, state.canTake) }), canTake() else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: image, colorSpace: space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.5]) else { return }
        emit(ScreenFrame(jpeg: jpeg, width: Int(image.extent.width), height: Int(image.extent.height)))
    }
}

/// A badge on the Mac's own screen for as long as the phone is watching, so the person at the Mac knows without relying on the small recording dot in the menu bar.
/// It ignores the mouse and never takes focus, and it is in the picture the phone sees.
@MainActor
final class ScreenSharingBadge {
    static let shared = ScreenSharingBadge()
    private var panel: NSPanel?

    func show() {
        guard panel == nil, let screen = NSScreen.main else { return }
        let content = NSHostingView(rootView: Label("Your iPhone is watching this screen", systemImage: "record.circle.fill")
            .font(.callout.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8)
            .background(.red.gradient, in: .capsule))
        let size = content.fittingSize
        let made = NSPanel(contentRect: NSRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 8, width: size.width, height: size.height),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        made.contentView = content
        made.isOpaque = false; made.backgroundColor = .clear; made.hasShadow = true
        made.level = .statusBar; made.ignoresMouseEvents = true; made.isReleasedWhenClosed = false
        made.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        made.setAccessibilityLabel("Your iPhone is watching this screen")
        made.orderFrontRegardless()
        panel = made
    }

    func hide() { panel?.close(); panel = nil }
}
