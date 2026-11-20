import CoreGraphics
import CoreText
import Foundation

/// A labeled grid over the shown image, for a control no mark covers: the model names a cell such as `C4`, then zooms into it. Columns are letters, rows are numbers, both from 1 at the top left.
struct GridSpec: Sendable, Equatable {
    let columns: Int
    let rows: Int

    static let cellTarget: CGFloat = 160
    static let range = 3...12

    /// A cell about `cellTarget` shown pixels on a side, within `range` cells each way, so a small image is not cut into slivers and a large one stays within the letters.
    init(for size: CGSize) {
        columns = min(max(Int((size.width / Self.cellTarget).rounded()), Self.range.lowerBound), Self.range.upperBound)
        rows = min(max(Int((size.height / Self.cellTarget).rounded()), Self.range.lowerBound), Self.range.upperBound)
    }

    static func name(column: Int, row: Int) -> String { "\(Character(UnicodeScalar(UInt8(65 + column))))\(row + 1)" }

    /// The cell `name` (`c4` is as good as `C4`) in an image of `size`, or nil when it names none.
    func cell(_ name: String, in size: CGSize) -> CGRect? {
        let text = name.trimmingCharacters(in: .whitespaces).uppercased()
        guard let letter = text.unicodeScalars.first, letter.value >= 65, letter.value < 65 + UInt32(columns), let row = Int(text.dropFirst()), (1...rows).contains(row) else { return nil }
        let (width, height) = (size.width / CGFloat(columns), size.height / CGFloat(rows))
        return CGRect(x: CGFloat(letter.value - 65) * width, y: CGFloat(row - 1) * height, width: width, height: height)
    }
}

/// Numbered boxes drawn on a copy of a screenshot, so a model reads a number off the picture and answers with a token.
enum Marks {
    /// Most marks one picture carries, which keeps the numbers legible and the table short. Unmeasured.
    static let limit = 80

    /// Where each number's chip sits and its size.
    struct Chip: Equatable {
        let number: Int
        let rect: CGRect
    }

    /// Shown pixels of type per shown pixel of the longer edge; a 1,280 px image gets 14 px numbers, a 2,048 px one 23. Never below 12.
    static func fontSize(for size: CGSize) -> CGFloat { max(12, (max(size.width, size.height) / 90).rounded()) }

    static func chipSize(_ number: Int, font: CGFloat) -> CGSize {
        let digits = CGFloat(String(number).count)
        return CGSize(width: (digits * 0.62 + 0.5) * font + 2, height: font * 1.25 + 2)
    }

    /// A chip for each of `boxes`, in order, as near its box as a free place allows: above the middle, below, right, left, then the outer corners, each at three distances. A place is free
    /// when it is inside `bounds`, not inside its own box, and covers no other chip and no other box, except a box over five times the chip both ways, which a chip may sit on.
    /// When no place is clear of the boxes, one clear of the chips only; when none is, above the box, moved into `bounds`. O(n x 24 x neighbours) with a grid for the boxes and chips.
    static func place(_ boxes: [CGRect], font: CGFloat, in bounds: CGRect) -> [Chip] {
        let gap = max(1, font / 12)
        var occupied = RectGrid(cell: font * 4), chips = RectGrid(cell: font * 4)
        var small: [Int: Int] = [:]
        for (index, box) in boxes.enumerated() {
            let chip = chipSize(index + 1, font: font)
            if box.width <= 5 * chip.width || box.height <= 5 * chip.height { small[occupied.insert(box)] = index }
        }
        var placed: [Chip] = []
        for (index, box) in boxes.enumerated() {
            let size = chipSize(index + 1, font: font)
            let options = spots(around: box, size: size, gap: gap)
            func boxFree(_ rect: CGRect) -> Bool { !occupied.near(rect).contains { small[$0] != nil && small[$0] != index && occupied.rects[$0].overlapArea(rect) > 0 } }
            func chipFree(_ rect: CGRect) -> Bool { !chips.near(rect).contains { chips.rects[$0].overlapArea(rect) > 0 } }
            let valid = options.filter { bounds.contains($0) }
            let spot = valid.first { chipFree($0) && boxFree($0) } ?? valid.first { chipFree($0) } ?? clamped(options[0], to: bounds, above: box)
            chips.insert(spot)
            placed.append(Chip(number: index + 1, rect: spot))
        }
        return placed
    }

    private static func spots(around box: CGRect, size: CGSize, gap: CGFloat) -> [CGRect] {
        [0, 1, 2].flatMap { step -> [CGRect] in
            let d = gap + CGFloat(step) * size.height / 2
            let (w, h) = (size.width, size.height)
            return [CGRect(x: box.midX - w / 2, y: box.minY - h - d, width: w, height: h),
                    CGRect(x: box.midX - w / 2, y: box.maxY + d, width: w, height: h),
                    CGRect(x: box.maxX + d, y: box.midY - h / 2, width: w, height: h),
                    CGRect(x: box.minX - w - d, y: box.midY - h / 2, width: w, height: h),
                    CGRect(x: box.maxX + d, y: box.minY - h - d, width: w, height: h),
                    CGRect(x: box.minX - w - d, y: box.minY - h - d, width: w, height: h),
                    CGRect(x: box.maxX + d, y: box.maxY + d, width: w, height: h),
                    CGRect(x: box.minX - w - d, y: box.maxY + d, width: w, height: h)]
        }
    }

    private static func clamped(_ rect: CGRect, to bounds: CGRect, above box: CGRect) -> CGRect {
        var out = rect
        out.origin.x = min(max(out.minX, bounds.minX), max(bounds.minX, bounds.maxX - out.width))
        out.origin.y = min(max(out.minY, bounds.minY), max(bounds.minY, bounds.maxY - out.height))
        if box.contains(out), box.minY - out.height >= bounds.minY { out.origin.y = box.minY - out.height }
        return out
    }

    /// Dark, saturated colors that carry white text at 4.5:1 or better, one per index, cycling through 20 hues spread by the golden ratio.
    static func color(_ index: Int) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let hue = (CGFloat(index % 20) * 0.618_033_988_749_895).truncatingRemainder(dividingBy: 1)
        var value: CGFloat = 0.62
        var color = convert(hue: hue, saturation: 0.85, value: value)
        while contrast(color) < 4.5, value > 0.05 { value *= 0.93; color = convert(hue: hue, saturation: 0.85, value: value) }
        return color
    }

    /// WCAG contrast of white text on `color`.
    static func contrast(_ color: (red: CGFloat, green: CGFloat, blue: CGFloat)) -> CGFloat {
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return 1.05 / (luminance + 0.05)
    }

    private static func convert(hue: CGFloat, saturation: CGFloat, value: CGFloat) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let sector = Int(hue * 6) % 6, fraction = hue * 6 - CGFloat(Int(hue * 6))
        let (p, q, t) = (value * (1 - saturation), value * (1 - saturation * fraction), value * (1 - saturation * (1 - fraction)))
        switch sector {
        case 0: return (value, t, p)
        case 1: return (q, value, p)
        case 2: return (p, value, t)
        case 3: return (p, q, value)
        case 4: return (t, p, value)
        default: return (value, p, q)
        }
    }

    /// `image` with a box and a numbered chip for each of `boxes` (rects of the image, origin top-left), each box outlined at a width scaled to the image, all boxes under all chips; and the grid
    /// when given. Nil when the bitmap cannot be made. O(boxes + pixels).
    static func draw(_ boxes: [CGRect], grid: GridSpec?, on image: CGImage) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.draw(image, in: CGRect(origin: .zero, size: size))
        // Drawing is top-left based, like the boxes.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let font = fontSize(for: size), stroke = max(2, (font / 7).rounded())
        if let grid { drawGrid(grid, size: size, font: font, in: context) }
        for (index, box) in boxes.enumerated() {
            let c = color(index)
            context.setStrokeColor(red: c.red, green: c.green, blue: c.blue, alpha: 1)
            context.setLineWidth(stroke)
            context.stroke(box.insetBy(dx: stroke / 2, dy: stroke / 2).standardized)
        }
        for chip in place(boxes, font: font, in: CGRect(origin: .zero, size: size)) {
            let c = color(chip.number - 1)
            context.setFillColor(red: c.red, green: c.green, blue: c.blue, alpha: 1)
            context.fill(chip.rect)
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineWidth(max(1, stroke / 2))
            context.stroke(chip.rect)
            text(String(chip.number), at: chip.rect, font: font, in: context)
        }
        return context.makeImage()
    }

    private static func drawGrid(_ grid: GridSpec, size: CGSize, font: CGFloat, in context: CGContext) {
        let (width, height) = (size.width / CGFloat(grid.columns), size.height / CGFloat(grid.rows))
        for pass in [(gray: CGFloat(0), line: max(3, font / 5)), (gray: CGFloat(1), line: max(1, font / 12))] {
            context.setStrokeColor(gray: pass.gray, alpha: 0.7)
            context.setLineWidth(pass.line)
            for column in 0...grid.columns { context.move(to: CGPoint(x: CGFloat(column) * width, y: 0)); context.addLine(to: CGPoint(x: CGFloat(column) * width, y: size.height)) }
            for row in 0...grid.rows { context.move(to: CGPoint(x: 0, y: CGFloat(row) * height)); context.addLine(to: CGPoint(x: size.width, y: CGFloat(row) * height)) }
            context.strokePath()
        }
        for column in 0..<grid.columns {
            for row in 0..<grid.rows {
                let label = GridSpec.name(column: column, row: row)
                let chip = CGRect(x: CGFloat(column) * width + 2, y: CGFloat(row) * height + 2, width: chipSize(99, font: font).width + font * 0.3, height: chipSize(0, font: font).height)
                context.setFillColor(gray: 0, alpha: 0.75)
                context.fill(chip)
                text(label, at: chip, font: font, in: context)
            }
        }
    }

    /// White text centered in `rect`, with a dark halo. The context is flipped to top-left, so the text is flipped back around its own baseline.
    private static func text(_ string: String, at rect: CGRect, font size: CGFloat, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, [])
        context.saveGState()
        context.translateBy(x: rect.midX - bounds.width / 2 - bounds.minX, y: rect.midY + bounds.height / 2 + bounds.minY)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        context.setTextDrawingMode(.fillStroke)
        context.setFillColor(gray: 1, alpha: 1)
        context.setStrokeColor(gray: 0, alpha: 0.6)
        context.setLineWidth(1)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
