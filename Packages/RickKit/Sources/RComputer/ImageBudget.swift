import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How large a screenshot the active model can afford.
public enum ImageBudget {
    /// Side of the square one vision token covers, as Qwen-class encoders cost it.
    static let patch = 28

    /// The shortest long edge any provider keeps (OpenAI, Google and the on-device model; see `CloudImage`). A larger image is shrunk after the model has aimed on it, so its x and y would be off.
    static let maxEdge = 2_048

    /// One image may take about a sixteenth of the context, at one vision token per patch.
    public static func maxPixels(contextSize: Int) -> Int {
        min(max(contextSize / 16, 512), 2048) * patch * patch
    }

    /// The size a model is shown `size` at: within `maxPixels` by area, so a wide window keeps its height, and within `maxEdge`. Never larger than `size`.
    static func shown(_ size: CGSize, maxPixels: Int) -> CGSize {
        let area = fit(width: max(1, Int(size.width)), height: max(1, Int(size.height)), maxPixels: maxPixels)
        return WindowCapture.fit(CGSize(width: area.width, height: area.height), maxEdge: maxEdge)
    }

    static func fit(width: Int, height: Int, maxPixels: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0, width * height > maxPixels, maxPixels > 0 else { return (width, height) }
        let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    public static func downscale(_ image: CGImage, maxPixels: Int) -> CGImage {
        let target = fit(width: image.width, height: image.height, maxPixels: maxPixels)
        return resize(image, width: target.width, height: target.height)
    }

    static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage {
        guard width != image.width || height != image.height,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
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
