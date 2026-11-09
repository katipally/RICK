import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import RComputer

private func page(_ lines: [String]) -> CGImage {
    let width = 900, height = 80 * lines.count + 40
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 44, nil),
                      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
    for (index, text) in lines.enumerated() {
        context.textPosition = CGPoint(x: 40, y: CGFloat(height - 80 * (index + 1)))
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
    }
    return context.makeImage()!
}

@Test func theLimitCountsOnlyTheLinesThatHoldTheSubstring() async {
    let image = page(["Weather today", "Inbox messages", "Calendar events", "Notes folder", "Save Draft"])
    let found = await DesktopOCR.recognize(image, limit: 2, substring: "save")
    #expect(found.count == 1 && found.first?.text.contains("Save") == true)
    let unfiltered = await DesktopOCR.recognize(image, limit: 2)
    #expect(unfiltered.count == 2)
}
