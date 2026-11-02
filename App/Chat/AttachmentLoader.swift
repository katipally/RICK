import AppKit
import ImageIO
import RChat
import UniformTypeIdentifiers

/// Loads dropped/opened files into chat attachments. Images become vision input;
/// text files become inline context.
enum AttachmentLoader {
    static let maxImageDimension: CGFloat = 1568 // Bound local image token use and latency
    static let maxTextBytes = 200_000

    static func load(url: URL) -> Attachment? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              size.isRegularFile == true, (size.fileSize ?? Int.max) <= 20_000_000 else { return nil }
        guard let type = UTType(filenameExtension: url.pathExtension) else {
            return loadText(url: url)
        }
        if type.conforms(to: .image) {
            return loadImage(url: url)
        }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .json) || type == .data {
            return loadText(url: url)
        }
        return loadText(url: url)
    }

    /// `load(url:)` off the main thread, which a large image or file would otherwise block.
    static func loadOffMain(url: URL) async -> Attachment? { await Task.detached { load(url: url) }.value }

    /// Decodes at reduced size, so a large photo is never held in memory at full resolution.
    static func loadImage(url: URL) -> Attachment? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxImageDimension,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let encoded = encodeImage(image) else { return nil }
        return Attachment(filename: url.lastPathComponent, image: encoded)
    }

    static func loadImage(_ image: NSImage, filename: String) -> Attachment? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let source = encodeImage(cgImage) else { return nil }
        return Attachment(filename: filename, image: source)
    }

    private static func loadText(url: URL) -> Attachment? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard data.count <= maxTextBytes, let text = String(data: data, encoding: .utf8), !text.contains("\0") else { return nil }
        return Attachment(filename: url.lastPathComponent, text: text)
    }

    private static func encodeImage(_ image: CGImage) -> ImageSource? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7,
                                                       kCGImageDestinationImageMaxPixelSize: maxImageDimension] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ImageSource(mediaType: "image/jpeg", base64Data: (data as Data).base64EncodedString())
    }
}
