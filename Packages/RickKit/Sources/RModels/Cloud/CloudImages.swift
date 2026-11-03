import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a provider takes in one image. Larger images are shrunk to fit, so a screenshot of any size is sent.
struct ImageLimits: Sendable, Equatable {
    var longEdge: Int
    var bytes: Int

    /// Claude's native ceiling is 2,576 px on the long edge (4,784 visual tokens); it downsizes anything larger itself, so sending more only
    /// costs upload time. One image may be 10 MB base64-encoded, which is 7.5 MB of bytes. Source: platform.claude.com vision, 2026-11-01.
    static let anthropic = ImageLimits(longEdge: 2_576, bytes: 7_500_000)

    /// OpenAI documents no per-image byte cap and resizes to 2,048 px on the long edge for most models (developers.openai.com vision, 2026-11-02).
    /// Servers behind the same wire differ, so the bytes stay under the strictest common cap, 4 MB of base64, which is 3 MB of bytes.
    static let openAI = ImageLimits(longEdge: 2_048, bytes: 3_000_000)

    /// Gemini documents no pixel limit, only a 20 MB request shared by every inline image. Its 768 px tiles cost tokens by area, so the
    /// long edge is kept to a few tiles. Each image gets an equal share of 14 MB of bytes, leaving room for text and base64 growth.
    static func google(images: Int) -> ImageLimits { ImageLimits(longEdge: 2_048, bytes: 14_000_000 / max(images, 1)) }
}

struct WireImage: Equatable {
    var mediaType: String
    var base64: String
}

enum CloudImage {
    private static let jpegQualities: [Double] = [0.85, 0.6, 0.4]
    private static let shrink = 0.75
    private static let smallest = 32

    /// PNG when it fits, else JPEG at falling quality, else a smaller picture, until it fits `limits`. O(pixels) per attempt, and the
    /// attempts are bounded because the long edge shrinks by a quarter each round. A picture that cannot fit even at the smallest size is dropped.
    static func encode(_ image: CGImage, limits: ImageLimits) -> WireImage? {
        var scale = min(1, Double(max(limits.longEdge, 1)) / Double(max(image.width, image.height, 1)))
        while true {
            let size = (width: max(1, Int((Double(image.width) * scale).rounded())), height: max(1, Int((Double(image.height) * scale).rounded())))
            if let png = data(image, size, type: .png, quality: nil, flatten: false), png.count <= limits.bytes { return WireImage(mediaType: "image/png", base64: png.base64EncodedString()) }
            for quality in jpegQualities {
                if let jpeg = data(image, size, type: .jpeg, quality: quality, flatten: true), jpeg.count <= limits.bytes { return WireImage(mediaType: "image/jpeg", base64: jpeg.base64EncodedString()) }
            }
            guard max(size.width, size.height) > smallest else { return nil }
            scale *= shrink
        }
    }

    private static func data(_ image: CGImage, _ size: (width: Int, height: Int), type: UTType, quality: Double?, flatten: Bool) -> Data? {
        var source = image
        if size.width != image.width || size.height != image.height || flatten {
            guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
            context.interpolationQuality = .high
            let area = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            if flatten { context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(area) }
            context.draw(image, in: area)
            guard let drawn = context.makeImage() else { return nil }
            source = drawn
        }
        let output = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, source, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        return CGImageDestinationFinalize(target) ? output as Data : nil
    }
}
