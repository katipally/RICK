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
    /// Vision blocks its caller, so it runs one request at a time off the cooperative pool, which it would otherwise exhaust.
    private static let queue = DispatchQueue(label: "rick.ocr", qos: .userInitiated)

    /// Reads `image` at its own resolution and reports positions in a `size`-pixel image, so text stays legible
    /// when the model sees a smaller copy. With `substring`, only lines that hold it are kept, each reporting the box of just those characters, and `limit` counts those lines.
    static func recognize(_ image: CGImage, size: CGSize? = nil, limit: Int = 60, substring: String? = nil) async -> [DesktopText] {
        let width = size?.width ?? CGFloat(image.width), height = size?.height ?? CGFloat(image.height)
        return await withCheckedContinuation { continuation in queue.async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let needle = substring?.folded
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                continuation.resume(returning: Array((request.results ?? []).lazy.compactMap { result -> DesktopText? in
                    guard let candidate = result.topCandidates(1).first, needle.map({ $0.isEmpty || candidate.string.folded.contains($0) }) ?? true else { return nil }
                    var box = result.boundingBox
                    if let substring, let range = candidate.string.range(of: substring, options: [.caseInsensitive, .diacriticInsensitive]),
                       let part = try? candidate.boundingBox(for: range) { box = part.boundingBox }
                    let rect = CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height)
                    return DesktopText(text: String(candidate.string.prefix(120)), x: Int(rect.midX), y: Int(rect.midY), rect: rect)
                }.prefix(limit)))
            } catch { continuation.resume(returning: []) }
        } }
    }
}
