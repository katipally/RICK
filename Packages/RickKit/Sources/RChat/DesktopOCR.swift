import CoreGraphics
import Vision

struct DesktopText: Sendable {
    let text: String
    let x: Int
    let y: Int
    /// Image pixels, origin top-left.
    let rect: CGRect
    var description: String { "(\(x),\(y)): \(text)" }
}

enum DesktopOCR {
    /// Reads `image` at its own resolution and reports positions in a `size`-pixel image, so text stays legible
    /// when the model sees a smaller copy.
    static func recognize(_ image: CGImage, size: CGSize? = nil, limit: Int = 60) async -> [DesktopText] {
        let width = size?.width ?? CGFloat(image.width), height = size?.height ?? CGFloat(image.height)
        return await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                return (request.results ?? []).prefix(limit).compactMap { result -> DesktopText? in
                    guard let candidate = result.topCandidates(1).first else { return nil }
                    let box = result.boundingBox
                    let rect = CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height)
                    return DesktopText(text: String(candidate.string.prefix(120)), x: Int(rect.midX), y: Int(rect.midY), rect: rect)
                }
            } catch { return [] }
        }.value
    }
}
