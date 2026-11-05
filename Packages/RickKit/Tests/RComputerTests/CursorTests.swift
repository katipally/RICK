import AppKit
import Testing
@testable import RComputer

@Test @MainActor func cursorRendersWithoutClippingItsHotspot() throws {
    let view = RickCursorView(frame: NSRect(x: 0, y: 0, width: 104, height: 80))
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    let preview = FileManager.default.temporaryDirectory.appendingPathComponent("rick-cursor-preview-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: preview) }
    try png.write(to: preview)
    #expect(view.bounds.contains(RickCursorView.tip))
    #expect(png.count > 1000)
}
