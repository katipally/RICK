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
}
