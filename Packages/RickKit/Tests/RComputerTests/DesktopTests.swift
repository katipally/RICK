import AppKit
import Testing
@testable import RChat
@testable import RComputer

@Test func keyboardChordsAreParsedAndUnknownKeysRejected() throws {
    let chord = try DesktopKey.parse("cmd+shift+l")
    #expect(chord.code == 37)
    #expect(chord.flags.contains(.maskCommand))
    #expect(chord.flags.contains(.maskShift))
    #expect(try DesktopKey.parse("RETURN").code == 36)
    #expect(throws: ChatError.self) { try DesktopKey.parse("CMD+made-up-key") }
    #expect(throws: ChatError.self) { try DesktopKey.parse("SHELL+L") }
}

@Test func screenshotsScaleToTheModelBudgetWithoutUpscaling() throws {
    #expect(ImageBudget.maxPixels(contextSize: 16_384) > ImageBudget.maxPixels(contextSize: 4_096))
    #expect(ImageBudget.maxPixels(contextSize: 0) > 0)
    let fitted = ImageBudget.fit(width: 5_760, height: 3_240, maxPixels: 800_000)
    #expect(fitted.width * fitted.height <= 800_000)
    #expect(abs(Double(fitted.width) / Double(fitted.height) - 16.0 / 9.0) < 0.01)
    #expect(ImageBudget.fit(width: 400, height: 300, maxPixels: 800_000) == (400, 300))
    let context = try #require(CGContext(data: nil, width: 2_000, height: 1_000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let small = ImageBudget.downscale(image, maxPixels: 200_000)
    #expect(small.width * small.height <= 200_000 && small.width == small.height * 2)
    #expect(ImageBudget.downscale(image, maxPixels: .max).width == 2_000)
}

@Test @MainActor func oneBudgetSpendsItsCallsThenRefuses() throws {
    let budget = ComputerBudget(calls: 2)
    try budget.spend(); try budget.spend()
    #expect(budget.exhausted)
    #expect(throws: ChatError.self) { try budget.spend() }
    #expect(ComputerBudget(calls: 10, time: .zero).exhausted)
}
