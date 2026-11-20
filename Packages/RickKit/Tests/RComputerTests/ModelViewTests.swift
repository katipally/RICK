import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import RComputer

private let budget = ImageBudget.maxPixels(contextSize: 128_000)
private let small = ImageBudget.maxPixels(contextSize: 8_192)

private func area(_ size: CGSize) -> Int { Int(size.width) * Int(size.height) }

@Test func aWideWindowKeepsItsHeightWithinTheAreaBudgetAndTheProviderEdge() {
    let size = ImageBudget.shown(CGSize(width: 5_000, height: 1_400), maxPixels: budget, limit: .general)
    #expect(area(size) <= budget && max(size.width, size.height) <= CGFloat(ImageBudget.maxEdge))
    #expect(size.height > 358, "the old 1280 px long edge left 358 px of height: \(size)")
    #expect(abs(size.width / size.height - 5_000.0 / 1_400.0) < 0.05, "the aspect ratio is kept")
    #expect(ImageBudget.shown(CGSize(width: 400, height: 300), maxPixels: budget, limit: .general) == CGSize(width: 400, height: 300), "a small window is never enlarged")
}

@Test func aWindowThatIsReadableWholeIsNotCropped() {
    let capture = CGSize(width: 2_880, height: 1_800)
    let text = [CGRect(x: 100, y: 100, width: 600, height: 28), CGRect(x: 100, y: 200, width: 600, height: 28)]
    let view = ModelView.choose(capture: capture, text: text, maxPixels: budget, limit: .general)
    #expect(!view.isCropped && view.region == CGRect(origin: .zero, size: capture))
    #expect(ModelView.choose(capture: capture, text: [], maxPixels: small, limit: .general).isCropped == false, "without text there is nothing to crop to")
}

@Test func aVeryWideWindowWithTextInAStripIsCroppedToTheStripWithoutDroppingText() {
    let capture = CGSize(width: 9_000, height: 1_200)
    let text = (0..<12).map { CGRect(x: 3_600, y: 80 + 85 * CGFloat($0), width: 1_800, height: 36) }
    let whole = ModelView(capture: capture, region: CGRect(origin: .zero, size: capture), size: ImageBudget.shown(capture, maxPixels: small, limit: .general))
    let view = ModelView.choose(capture: capture, text: text, maxPixels: small, limit: .general)
    #expect(view.isCropped)
    #expect(text.allSatisfy { view.region.contains($0) }, "\(view.region)")
    #expect(view.region.minX > 0 && view.region.maxX < capture.width)
    #expect(view.scale > whole.scale && area(view.size) <= small)
    #expect(whole.scale * 36 < CGFloat(ImageBudget.patch) / 2 && view.scale * 36 >= CGFloat(ImageBudget.patch) / 2, "cropped because the whole view could not be read and the crop can")
}

@Test func aCropThatStillCannotBeReadIsNotWorthTheLostContext() {
    let capture = CGSize(width: 9_000, height: 1_200)
    let text = [CGRect(x: 100, y: 100, width: 8_000, height: 6), CGRect(x: 100, y: 900, width: 8_000, height: 6)]
    #expect(!ModelView.choose(capture: capture, text: text, maxPixels: small, limit: .general).isCropped)
}

@Test func aPixelOfTheShownImageMapsBackOntoTheCaptureAndTheOtherWay() {
    let view = ModelView(capture: CGSize(width: 9_000, height: 1_200), region: CGRect(x: 3_000, y: 200, width: 3_000, height: 800), size: CGSize(width: 1_500, height: 400))
    #expect(view.capturePixel(x: 0, y: 0) == (3_000, 200) && view.capturePixel(x: 1_500, y: 400) == (6_000, 1_000) && view.capturePixel(x: 750, y: 200) == (4_500, 600))
    let rect = CGRect(x: 4_000, y: 300, width: 200, height: 40)
    #expect(view.captureRect(view.shownRect(rect)) == rect)
    let text = DesktopText(text: "a", x: 4_100, y: 320, rect: rect)
    #expect(view.shown(text).x == 550 && view.shown(text).y == 60, "\(view.shown(text))")
    let whole = ModelView(capture: CGSize(width: 2_000, height: 1_000), region: CGRect(x: 0, y: 0, width: 2_000, height: 1_000), size: CGSize(width: 1_000, height: 500))
    #expect(whole.capturePixel(x: 100, y: 50) == (200, 100))
}

@Test func theShownImageHasTheSizeOfItsViewAndHoldsTheRegion() {
    let context = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let view = ModelView(capture: CGSize(width: 400, height: 200), region: CGRect(x: 100, y: 50, width: 200, height: 100), size: CGSize(width: 100, height: 50))
    let image = view.render(context.makeImage()!)
    #expect(image.width == 100 && image.height == 50)
}

@Test func anActIsConvertedFromTheShownImageToTheCaptureOnlyWhenAimed() {
    let view = ModelView(capture: CGSize(width: 2_000, height: 1_000), region: CGRect(x: 500, y: 100, width: 1_000, height: 500), size: CGSize(width: 500, height: 250))
    let click = AppControl.inCapture(ComputerAction(action: .click, app: "a", x: 10, y: 20), view: view)
    #expect(click.x == 520 && click.y == 140)
    let drag = AppControl.inCapture(ComputerAction(action: .drag, app: "a", x: 10, y: 20, end_x: 100, end_y: 50), view: view)
    #expect(drag.end_x == 700 && drag.end_y == 200)
    let token = ComputerAction(action: .click, app: "a", element_token: "s00000001:3")
    #expect(AppControl.inCapture(token, view: view).x == nil)
    #expect(AppControl.inCapture(click, view: nil).x == 520, "with no view the act is left as it is")
}

@Test func tilesCoverTheImageOnceByTheirCoresAndNeverExceedTheEdge() {
    let size = CGSize(width: 7_600, height: 2_100)
    let tiles = DesktopOCR.tiles(of: size, edge: 2_048)
    #expect(tiles.count > 1 && tiles.allSatisfy { $0.rect.width <= 2_048 && $0.rect.height <= 2_048 })
    #expect(tiles.reduce(0) { $0 + $1.core.width * $1.core.height } == size.width * size.height, "the cores partition the image, so no line is read twice")
    #expect(tiles.allSatisfy { CGRect(origin: .zero, size: size).contains($0.rect) && $0.rect.contains($0.core) })
    #expect(tiles.contains { $0.rect.maxX == 7_600 } && tiles.contains { $0.rect.maxY == 2_100 })
    let one = DesktopOCR.tiles(of: CGSize(width: 1_600, height: 900), edge: 2_048)
    #expect(one.count == 1 && one[0].rect == one[0].core && one[0].rect.size == CGSize(width: 1_600, height: 900))
}

@Test func textFarAcrossAVeryWideImageIsReadWithItsPosition() async {
    let width = 4_800, height = 700
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 44, nil),
                      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
    context.textPosition = CGPoint(x: 3_900, y: 350)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Quarterly revenue report", attributes: attributes)), context)
    let found = await DesktopOCR.recognize(context.makeImage()!, limit: .max)
    #expect(found.count == 1 && found[0].text.contains("revenue"), "\(found)")
    #expect(found.first.map { $0.rect.minX > 3_800 && $0.rect.midY > 300 && $0.rect.midY < 400 } == true, "\(found)")
}
