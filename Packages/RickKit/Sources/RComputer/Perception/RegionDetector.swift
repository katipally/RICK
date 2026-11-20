import CoreGraphics
import Foundation
import Vision

/// Finds text and control candidates in a screenshot with Apple's own Vision requests: no model is shipped or downloaded. Everything it returns is in image pixels, origin top-left.
enum RegionDetector {
    /// Sizes below are in points, so the same limits hold on a 1x and a 3x capture. All unmeasured.
    /// An icon glyph found by contour: both sides within this, and no thinner than 1 to 4.
    static let glyphPoints: ClosedRange<CGFloat> = 10...80
    static let glyphAspect: ClosedRange<CGFloat> = 0.25...4
    /// The smallest rectangle taken for a control, and the largest share of the image one may cover before it is the window itself.
    static let rectangleMinPoints: CGFloat = 14
    static let rectangleMaxShare: CGFloat = 0.5
    /// Vision scales the image to this before it looks for contours, which bounds their cost on a large capture.
    static let contourDimension = 1_024
    static let contourDepth = 3
    /// A busy screen holds thousands of contours; these bound the walk and the list.
    static let contourVisits = 20_000
    static let shapeLimit = 2_000

    /// A box Vision gives as a fraction of the image with its origin bottom-left, as a box of image pixels with its origin top-left.
    static func pixelBox(_ normalized: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: normalized.minX * size.width, y: (1 - normalized.maxY) * size.height, width: normalized.width * size.width, height: normalized.height * size.height)
    }

    /// Every text line `DesktopOCR` reads (accurate level, tiled when large), or `text` when the caller already read it, and every shape box, with what could not be read said in `shortfall`. Vision requests run off the main actor.
    @concurrent static func detect(_ image: CGImage, pixelsPerPoint: CGFloat, text read: ScreenText? = nil) async throws -> (regions: [Region], shortfall: String?) {
        async let boxes = shapes(in: image, pixelsPerPoint: pixelsPerPoint)
        let text: ScreenText
        if let read { text = read } else { text = try await DesktopOCR.read(image) }
        let words = text.unavailable == nil ? text.lines.map { Region(box: $0.rect, kind: .text, label: $0.text) } : []
        let shapes = await boxes
        return (words + shapes, text.unavailable ?? text.shortfall)
    }

    private static func shapes(in image: CGImage, pixelsPerPoint: CGFloat) async -> [Region] {
        async let boxy = rectangles(in: image, pixelsPerPoint: pixelsPerPoint)
        async let dark = glyphs(in: image, darkOnLight: true, pixelsPerPoint: pixelsPerPoint)
        async let light = glyphs(in: image, darkOnLight: false, pixelsPerPoint: pixelsPerPoint)
        let (rects, darkGlyphs, lightGlyphs) = await (boxy, dark, light)
        return Array((rects + darkGlyphs + lightGlyphs).prefix(shapeLimit))
    }

    /// Buttons, fields and cards: four-cornered shapes whose corners are near right angles. O(pixels) in Vision.
    private static func rectangles(in image: CGImage, pixelsPerPoint: CGFloat) async -> [Region] {
        let size = CGSize(width: image.width, height: image.height)
        var request = DetectRectanglesRequest()
        request.minimumAspectRatio = 0.05
        request.maximumAspectRatio = 1
        request.quadratureToleranceDegrees = 15
        request.minimumSize = Float(min(1, max(0.005, rectangleMinPoints * pixelsPerPoint / max(1, min(size.width, size.height)))))
        request.minimumConfidence = 0.4
        request.maximumObservations = 0
        guard let found = try? await request.perform(on: image) else { return [] }
        return found.compactMap { shape in
            let corners = [shape.topLeft, shape.topRight, shape.bottomRight, shape.bottomLeft]
            let (xs, ys) = (corners.map(\.x), corners.map(\.y))
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
            let box = pixelBox(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), in: size)
            guard box.width >= rectangleMinPoints * pixelsPerPoint, box.height >= rectangleMinPoints * pixelsPerPoint, box.area <= rectangleMaxShare * size.width * size.height else { return nil }
            return Region(box: box, kind: .control)
        }
    }

    /// Icon-sized dark shapes on a light ground, or light shapes on a dark one, which is what a glyph in a toolbar is. Letters pass the same filter, so `RegionMerge` drops the ones inside text.
    /// O(pixels) in Vision, then O(contours) to walk, at most `contourVisits`.
    private static func glyphs(in image: CGImage, darkOnLight: Bool, pixelsPerPoint: CGFloat) async -> [Region] {
        let size = CGSize(width: image.width, height: image.height)
        var request = DetectContoursRequest()
        request.detectsDarkOnLight = darkOnLight
        request.contrastPivot = nil
        request.maximumImageDimension = contourDimension
        guard let found = try? await request.perform(on: image) else { return [] }
        var boxes: [CGRect] = [], visits = 0
        func walk(_ contours: [ContoursObservation.Contour], depth: Int) {
            for contour in contours where visits < contourVisits {
                visits += 1
                boxes.append(pixelBox(contour.normalizedPath.boundingBoxOfPath, in: size))
                if depth < contourDepth { walk(contour.childContours, depth: depth + 1) }
            }
        }
        walk(found.topLevelContours, depth: 1)
        let sides = glyphPoints.lowerBound * pixelsPerPoint...glyphPoints.upperBound * pixelsPerPoint
        return boxes.filter { sides.contains($0.width) && sides.contains($0.height) && glyphAspect.contains($0.width / $0.height) }.map { Region(box: $0, kind: .control, glyph: true) }
    }
}
