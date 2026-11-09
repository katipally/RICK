import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How large a screenshot the active model can afford.
public enum ImageBudget {
    /// One image may take about a sixteenth of the context, at one vision token per 28 by 28 patch as Qwen-class
    /// encoders cost it.
    public static func maxPixels(contextSize: Int) -> Int {
        min(max(contextSize / 16, 512), 2048) * 28 * 28
    }

    static func fit(width: Int, height: Int, maxPixels: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0, width * height > maxPixels, maxPixels > 0 else { return (width, height) }
        let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    public static func downscale(_ image: CGImage, maxPixels: Int) -> CGImage {
        let target = fit(width: image.width, height: image.height, maxPixels: maxPixels)
        guard target.width != image.width || target.height != image.height,
              let context = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        return context.makeImage() ?? image
    }

    /// The most a screenshot attached to a model's turn may weigh. A 1280 px window of ordinary UI is usually 80 to 200 KB at the first quality.
    public static let maxAttachedBytes = 300_000

    /// `image` as JPEG, at the best quality that fits `maxBytes`; the lowest is returned when none does. Nil if it cannot be encoded. O(pixels), at most three passes.
    public static func jpeg(_ image: CGImage, maxBytes: Int = maxAttachedBytes) -> Data? {
        var encoded: Data?
        for quality in [0.6, 0.4, 0.25] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return encoded }
            encoded = data as Data
            if data.length <= maxBytes { break }
        }
        return encoded
    }
}
