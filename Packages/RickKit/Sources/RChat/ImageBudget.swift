import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How large a screenshot the active model can afford.
public enum ImageBudget {
    /// Side of the patch that image cost is counted in: Claude pads an image up to whole patches and caps their number (`Limit.patches`), and `maxPixels` spends one context token per patch.
    package static let patch = 28

    /// The shortest long edge any provider keeps (OpenAI, Google and the on-device model; see `CloudImage`). A larger image is shrunk after the model has aimed on it, so its x and y would be off.
    package static let maxEdge = 2_048

    /// What one image may be before its provider shrinks it on its own. A shrink after the model has aimed on the image moves every x and y it chose, so a screenshot is sent already within this.
    package struct Limit: Sendable, Equatable {
        package var longEdge: Int
        /// Claude also caps the patches of an image, `ceil(width / patch) * ceil(height / patch)`. Nil for a provider with no such cap.
        package var patches: Int?

        package init(longEdge: Int, patches: Int?) { self.longEdge = longEdge; self.patches = patches }

        package static let general = Limit(longEdge: ImageBudget.maxEdge, patches: nil)
        /// Claude before 4.7. Source: platform.claude.com/docs/en/build-with-claude/vision, 2026-11-19.
        package static let claudeStandard = Limit(longEdge: 1_568, patches: 1_568)
        /// Claude 4.7 and later. Source: platform.claude.com/docs/en/build-with-claude/vision, 2026-11-19.
        package static let claudeHighResolution = Limit(longEdge: 2_576, patches: 4_784)

        /// The limit of the provider and model a turn runs on, as `LocalBackend.provider` and `modelName` name them. A Claude model reached through another provider keeps Claude's limit.
        /// An id whose version cannot be read gets the standard tier, which sits inside the high one, so a wrong guess costs detail and never coordinates.
        package static func of(provider: String?, model: String?) -> Limit {
            let name = (model ?? "").lowercased()
            guard provider?.lowercased() == "anthropic" || name.contains("claude") || name.contains("fable") || name.contains("mythos") else { return .general }
            return isHighResolution(name) ? .claudeHighResolution : .claudeStandard
        }

        /// Opus, Sonnet and Haiku from 4.7 on by the version after the family (`claude-opus-4-7`, `claude-sonnet-5-5`, `claude-opus-5`); Fable and Mythos are all 5 or later.
        private static func isHighResolution(_ name: String) -> Bool {
            let parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            if parts.contains(where: { $0 == "fable" || $0 == "mythos" }) { return true }
            guard let family = parts.firstIndex(where: { ["opus", "sonnet", "haiku"].contains($0) }) else { return false }
            // A date such as 20251001 is not a version.
            let numbers = parts[(family + 1)...].prefix(2).prefix { $0.count <= 2 }.compactMap { Int($0) }
            guard let major = numbers.first else { return false }
            return major > 4 || (major == 4 && (numbers.dropFirst().first ?? 0) >= 7)
        }

        /// Whether an image this size is left as it is. Claude pads an image up to whole patches before it checks either limit.
        package func fits(width: Int, height: Int) -> Bool {
            guard let patches else { return max(width, height) <= longEdge }
            let across = (width + ImageBudget.patch - 1) / ImageBudget.patch, down = (height + ImageBudget.patch - 1) / ImageBudget.patch
            return across * down <= patches && max(across, down) * ImageBudget.patch <= longEdge
        }

        /// `size` shrunk, keeping its aspect ratio, to the largest that `fits`. O(log edge).
        package func fitted(_ size: CGSize) -> CGSize {
            let width = max(1, Int(size.width)), height = max(1, Int(size.height))
            guard !fits(width: width, height: height) else { return size }
            let wide = width >= height, ratio = Double(max(width, height)) / Double(min(width, height))
            func edges(_ long: Int) -> (width: Int, height: Int) {
                let short = max(Int((Double(long) / ratio).rounded(.toNearestOrEven)), 1)
                return wide ? (long, short) : (short, long)
            }
            var low = 1, high = max(width, height)
            while low + 1 < high {
                let mid = (low + high) / 2, candidate = edges(mid)
                if fits(width: candidate.width, height: candidate.height) { low = mid } else { high = mid }
            }
            let result = edges(low)
            return CGSize(width: result.width, height: result.height)
        }
    }

    /// One image may take about a sixteenth of the context, at one vision token per patch.
    public static func maxPixels(contextSize: Int) -> Int {
        min(max(contextSize / 16, 512), 2048) * patch * patch
    }

    /// The size a model is shown `size` at: within `maxPixels` by area, so a wide window keeps its height, and within `limit`. Never larger than `size`.
    package static func shown(_ size: CGSize, maxPixels: Int, limit: Limit) -> CGSize {
        let area = fit(width: max(1, Int(size.width)), height: max(1, Int(size.height)), maxPixels: maxPixels)
        return limit.fitted(CGSize(width: area.width, height: area.height))
    }

    package static func fit(width: Int, height: Int, maxPixels: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0, width * height > maxPixels, maxPixels > 0 else { return (width, height) }
        let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    public static func downscale(_ image: CGImage, maxPixels: Int) -> CGImage {
        let target = fit(width: image.width, height: image.height, maxPixels: maxPixels)
        return resize(image, width: target.width, height: target.height)
    }

    package static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage {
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
