import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RChat
import Testing
import UniformTypeIdentifiers
@testable import RComputer

/// A window-like image: a flat background with `lines` rows of 26 px text, so PNG and Vision see what they see on a real window.
func syntheticWindow(width: Int, height: Int, noisy: Bool = false) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    context.setFillColor(CGColor(gray: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if noisy, let base = context.data {
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var seed: UInt32 = 12345
        for index in stride(from: 0, to: context.bytesPerRow * height, by: 4) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let gray = UInt8(200 + (seed >> 28))
            bytes[index + 1] = gray; bytes[index + 2] = gray; bytes[index + 3] = gray
        }
    }
    let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 26, nil),
                      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
    var row = 0
    while 60 + row * 44 < height {
        for column in 0..<max(1, width / 700) {
            let origin = CGPoint(x: CGFloat(40 + column * 700), y: CGFloat(height - 60 - row * 44))
            context.textPosition = origin
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Row \(row) column \(column) quarterly report summary", attributes: attributes)), context)
        }
        row += 1
    }
    return context.makeImage()!
}

private func ms(_ work: () -> Void) -> Double {
    let clock = ContinuousClock(), start = clock.now
    work()
    let elapsed = clock.now - start
    return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
}

private func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

@Test func captureCostsAtNativeResolution() async {
    for (width, height, noisy) in [(2560, 1600, false), (3200, 1800, false), (3200, 1800, true), (5120, 2880, false)] {
        let image = syntheticWindow(width: width, height: height, noisy: noisy)
        let model = ImageBudget.fit(width: width, height: height, maxPixels: ImageBudget.maxPixels(contextSize: 8192))
        var encoded = Data(), decoded: CGImage?, base: String = "", back = Data()
        let encode = ms { encoded = png(image) }
        let b64 = ms { base = encoded.base64EncodedString(); back = Data(base64Encoded: base) ?? Data() }
        let decode = ms { decoded = CGImageSourceCreateWithData(back as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } }
        var signature: PixelSignature?
        let sign = ms { signature = PixelSignature(decoded!) }
        var resized: CGImage?
        let resize = ms { resized = ImageBudget.resize(decoded!, width: model.width, height: model.height) }
        var thumb: CGImage?
        let thumbnail = ms {
            let source = CGImageSourceCreateWithData(back as CFData, nil)!
            thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max(model.width, model.height), kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        var data: Data?
        let jpeg = ms { data = ImageBudget.jpeg(resized!) }
        #expect(decode + sign + resize + jpeg < 2_000)
        print("PERF \(width)x\(height) noisy=\(noisy) png=\(encoded.count / 1000)KB encode=\(Int(encode))ms b64=\(Int(b64))ms decode=\(Int(decode))ms signature=\(Int(sign))ms resize=\(Int(resize))ms thumb=\(Int(thumbnail))ms jpeg=\((data?.count ?? 0) / 1000)KB \(Int(jpeg))ms")
        _ = (signature, thumb)
    }
}

/// Holds the shared `rick.ocr` queue for seconds, so a timeboxed read in another test would time out waiting behind it: run with RICK_PERF=1, alone.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_PERF"] == "1")) func visionCostPerTile() async {
    let image = syntheticWindow(width: 7600, height: 2100)
    let clock = ContinuousClock()
    for _ in 0..<3 {
        let start = clock.now
        let lines = await DesktopOCR.recognize(image, limit: .max)
        print("PERF ocr 7600x2100 lines=\(lines.count) \((clock.now - start))")
    }
}

private func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
    return Double(info.resident_size) / 1_048_576
}

private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

/// Run alone for a clean idle reading: the CPU time is the whole process's, so other tests running beside it show up in it.
@Test func warmingVisionReportsItsMemoryAndIdleCost() async throws {
    let image = syntheticWindow(width: 1600, height: 900)
    let beforeMemory = residentMB()
    let warm = ms { DesktopOCR.loadModels() }
    let afterMemory = residentMB()
    let cpu = cpuSeconds()
    try await Task.sleep(for: .seconds(3))
    let idle = cpuSeconds() - cpu
    let clock = ContinuousClock(), start = clock.now
    _ = await DesktopOCR.recognize(image, limit: .max)
    print("PERF warm=\(Int(warm))ms rss \(Int(beforeMemory))->\(Int(afterMemory))MB idleCPU3s=\(String(format: "%.3f", idle))s firstRead=\(clock.now - start)")
    #expect(warm < 30_000)
}

private func reply(_ image: CGImage) -> JSONValue {
    .object(["structuredContent": .object(["snapshot_id": .string("s1"), "capture_id": .string("c1")]),
             "content": .array([.object(["type": .string("image"), "data": .string(png(image).base64EncodedString())])])])
}

@Test func aNoisyNativeScreenshotOverSixMegabytesIsStillDecoded() async {
    let image = syntheticWindow(width: 3200, height: 1800, noisy: true)
    #expect(png(image).count > 6_000_000)
    let read = WindowRead(reply(image))
    #expect(read?.image?.width == 3200 && read?.capture?.size == CGSize(width: 3200, height: 1800))
}

@Test func aScreenshotPastTheCapturePixelCapIsNotDecoded() async {
    let image = syntheticWindow(width: 4200, height: 4000)
    #expect(4200 * 4000 > WindowCapture.maxCapturePixels)
    #expect(WindowRead(reply(image))?.image == nil)
}
