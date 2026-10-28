import CoreGraphics
import Vision

struct DesktopText: Sendable {
    let text: String
    let x: Int
    let y: Int
    var description: String { "(\(x),\(y)): \(text)" }
}

enum DesktopOCR {
    static func recognize(_ image: CGImage) async -> [DesktopText] {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                return (request.results ?? []).prefix(40).compactMap { result -> DesktopText? in
                    guard let candidate = result.topCandidates(1).first else { return nil }
                    let box = result.boundingBox
                    let x = Int(box.midX * Double(image.width))
                    let y = Int((1 - box.midY) * Double(image.height))
                    return DesktopText(text: String(candidate.string.prefix(120)), x: x, y: y)
                }
            } catch { return [] }
        }.value
    }
}
