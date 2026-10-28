import ApplicationServices
import CoreGraphics
import CoreText
import Foundation

/// An accessibility element positioned on screen, in points.
struct DesktopElement: Sendable, Equatable {
    let ref: String
    let role: String
    let label: String
    let frame: CGRect
}

/// A numbered target drawn on the screenshot. The model picks a number, never raw coordinates.
struct Mark: Sendable, Equatable {
    let id: Int
    /// Image pixels, origin top-left.
    let rect: CGRect
    let label: String
    /// AX role without its prefix, or `text` for OCR-only marks.
    let kind: String
    let ref: String?

    var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    var description: String { "\(id) \(kind)\(label.isEmpty ? "" : " “\(label.brief(50))”")" }
}

enum SetOfMarks {
    /// Marks from accessibility elements first (they carry real roles and refs), then OCR text boxes the
    /// elements do not already cover, numbered in reading order.
    static func build(elements: [DesktopElement], texts: [DesktopText], captureFrame: CGRect,
                      imageSize: CGSize, maxMarks: Int) -> [Mark] {
        guard captureFrame.width > 0, captureFrame.height > 0, imageSize.width > 0, imageSize.height > 0 else { return [] }
        let bounds = CGRect(origin: .zero, size: imageSize)
        let sx = imageSize.width / captureFrame.width, sy = imageSize.height / captureFrame.height
        typealias Candidate = (rect: CGRect, label: String, kind: String, ref: String?)
        var chosen: [Candidate] = []
        for element in elements {
            let rect = CGRect(x: (element.frame.minX - captureFrame.minX) * sx, y: (element.frame.minY - captureFrame.minY) * sy,
                              width: element.frame.width * sx, height: element.frame.height * sy).intersection(bounds)
            // Containers that fill the window say nothing about where to click.
            guard !rect.isNull, rect.width >= 6, rect.height >= 6, rect.width * rect.height < bounds.width * bounds.height * 0.5 else { continue }
            chosen.append((rect, element.label, String(element.role.dropFirst(2)).lowercased(), element.ref))
        }
        chosen = Array(chosen.prefix(maxMarks))
        let covered = chosen.map(\.rect)
        for text in texts where chosen.count < maxMarks {
            let area = text.rect.width * text.rect.height
            guard area > 0, !covered.contains(where: { $0.intersection(text.rect).width * $0.intersection(text.rect).height > area * 0.5 }) else { continue }
            chosen.append((text.rect, text.text, "text", nil))
        }
        // Rows of similar height read left to right, then top to bottom.
        let row = max(8, chosen.map(\.rect.height).sorted()[chosen.count / 2 ..< chosen.count].first ?? 16)
        chosen.sort { (Int($0.rect.minY / row), $0.rect.minX) < (Int($1.rect.minY / row), $1.rect.minX) }
        return chosen.enumerated().map { Mark(id: $0 + 1, rect: $1.rect, label: $1.label, kind: $1.kind, ref: $1.ref) }
    }

    /// The screen point (in points) a mark's centre lands on.
    static func screenPoint(of mark: Mark, captureFrame: CGRect, imageSize: CGSize) -> CGPoint {
        CGPoint(x: captureFrame.minX + mark.center.x * captureFrame.width / imageSize.width,
                y: captureFrame.minY + mark.center.y * captureFrame.height / imageSize.height)
    }

    /// Mark count that stays legible: one mark per roughly 12,000 pixels of the model's image.
    static func limit(imagePixels: Int) -> Int { min(max(imagePixels / 12_000, 24), 90) }

    private static let palette: [CGColor] = [
        CGColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1), CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1),
        CGColor(red: 0.1, green: 0.6, blue: 0.25, alpha: 1), CGColor(red: 0.85, green: 0.45, blue: 0.05, alpha: 1),
        CGColor(red: 0.55, green: 0.2, blue: 0.8, alpha: 1), CGColor(red: 0.0, green: 0.55, blue: 0.6, alpha: 1)
    ]

    /// Draws each mark's box and number onto a copy of the screenshot.
    static func render(_ image: CGImage, marks: [Mark]) -> CGImage {
        guard !marks.isEmpty, let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return image }
        let height = CGFloat(image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let fontSize = max(11, CGFloat(min(image.width, image.height)) * 0.018)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        context.setLineWidth(max(1.5, fontSize / 7))
        for mark in marks {
            let color = palette[mark.id % palette.count]
            let box = CGRect(x: mark.rect.minX, y: height - mark.rect.maxY, width: mark.rect.width, height: mark.rect.height)
            context.setStrokeColor(color)
            context.stroke(box)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(mark.id), attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let tab = CGRect(x: box.minX, y: min(box.maxY, height - fontSize * 1.4), width: width + fontSize * 0.6, height: fontSize * 1.4)
            context.setFillColor(color)
            context.fill(tab)
            context.textPosition = CGPoint(x: tab.minX + fontSize * 0.3, y: tab.minY + fontSize * 0.3)
            CTLineDraw(line, context)
        }
        return context.makeImage() ?? image
    }
}

/// How large a screenshot the active model can afford.
enum ImageBudget {
    /// One image may take about a sixteenth of the context, the same cost MLXBackend assumes per image, and
    /// one vision token covers roughly a 28 by 28 patch for Qwen-class encoders.
    static func maxPixels(contextSize: Int) -> Int {
        min(max(contextSize / 16, 512), 2048) * 28 * 28
    }

    static func fit(width: Int, height: Int, maxPixels: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0, width * height > maxPixels, maxPixels > 0 else { return (width, height) }
        let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    static func downscale(_ image: CGImage, maxPixels: Int) -> CGImage {
        let target = fit(width: image.width, height: image.height, maxPixels: maxPixels)
        guard target.width != image.width || target.height != image.height,
              let context = CGContext(data: nil, width: target.width, height: target.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        return context.makeImage() ?? image
    }
}

extension ElementSearch {
    /// Labelled or operable elements inside `area`, for drawing marks. Bounded like every walk.
    static func screenElements(root: any UIElementRef, within area: CGRect, budget: inout WalkBudget) -> [DesktopElement] {
        var result: [DesktopElement] = []
        let containers: Set<String> = [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXToolbarRole, kAXListRole, kAXTableRole, kAXOutlineRole, "AXWebArea"]
        walk(root, budget: &budget) { _, path, node in
            guard !path.isEmpty, let frame = node.frame, frame.intersects(area), !containers.contains(node.role),
                  node.isActionable || !node.label.isEmpty else { return }
            result.append(DesktopElement(ref: ElementRef(path: path, node: node).text, role: node.role, label: node.label, frame: frame))
        }
        return result
    }
}
