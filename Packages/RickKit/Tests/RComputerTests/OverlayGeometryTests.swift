import CoreGraphics
import Testing
@testable import RChat
@testable import RComputer

@Test func overlayGeometryHandlesNegativeOriginsAndRemovedDisplays() {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let left = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
    #expect(OverlayGeometry.cocoaPoint(CGPoint(x: -500, y: 200), primaryHeight: 900) == CGPoint(x: -500, y: 700))
    #expect(OverlayGeometry.clamped(CGPoint(x: -500, y: 300), to: [primary, left]) == CGPoint(x: -500, y: 300))
    #expect(OverlayGeometry.clamped(CGPoint(x: -500, y: 300), to: [primary]) == CGPoint(x: 0, y: 300))
    #expect(OverlayGeometry.clamped(CGPoint(x: 5000, y: 5000), to: [primary]) == CGPoint(x: 1439, y: 899))
    #expect(OverlayGeometry.clamped(CGPoint(x: 1, y: 1), to: []) == CGPoint(x: 1, y: 1))
    let size = CGSize(width: 300, height: 60)
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: -900, y: 400), visibleFrames: [primary, left], margin: 16) == CGPoint(x: -316, y: 904))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: 5, y: 5), visibleFrames: [primary, left], margin: 16) == CGPoint(x: 1124, y: 824))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: CGPoint(x: 9999, y: 9999), visibleFrames: [primary], margin: 16) == CGPoint(x: 1124, y: 824))
    let tiny = CGRect(x: 0, y: 0, width: 200, height: 40)
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: .zero, visibleFrames: [tiny], margin: 16) == CGPoint(x: 0, y: 0))
    #expect(OverlayGeometry.controlsOrigin(size: size, mouse: .zero, visibleFrames: [], margin: 16) == nil)
}
