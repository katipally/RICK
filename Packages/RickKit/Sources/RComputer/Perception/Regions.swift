import CoreGraphics
import Foundation

/// A piece of text or a control candidate found in a screenshot. `box` is in capture pixels, origin top-left.
struct Region: Sendable, Equatable {
    enum Kind: String, Sendable { case text, control }
    var box: CGRect
    var kind: Kind
    var label = ""
    /// The token of the accessibility row whose frame this box is, when it is one.
    var ax: String?
    /// A dark or light shape the size of an icon, found by contour. It is dropped where it only sits inside text.
    var glyph = false
    /// Index in the merged list of the smallest control that holds this box.
    var parent: Int?
}

extension CGRect {
    var area: CGFloat { max(0, width) * max(0, height) }
    func overlapArea(_ other: CGRect) -> CGFloat { intersection(other).area }
}

/// A uniform hash grid over rects, so a neighbour query touches the few rects near it and not all of them. A rect that spans more than `spread` cells is kept aside and met by every
/// query, so a window-sized box is one entry, not thousands. Insert O(cells covered); query O(cells covered + neighbours + wide rects).
struct RectGrid {
    private struct Cell: Hashable { let x: Int32, y: Int32 }
    static let spread = 64
    private let size: CGFloat
    private(set) var rects: [CGRect] = []
    private var cells: [Cell: [Int]] = [:]
    private var wide: [Int] = []
    private var visited: [Int] = []
    private var epoch = 0

    init(cell: CGFloat) { size = max(cell, 1) }

    /// A grid sized to the median larger side of `rects`, which makes most of them cover one to four cells.
    init(sizedFor rects: [CGRect]) {
        let sides = rects.map { max($0.width, $0.height) }.sorted()
        self.init(cell: max(sides.isEmpty ? 16 : sides[sides.count / 2], 16))
    }

    private func span(_ rect: CGRect) -> (x: ClosedRange<Int32>, y: ClosedRange<Int32>)? {
        func index(_ value: CGFloat) -> Int32? { value.isFinite ? Int32(max(min((value / size).rounded(.down), 1e9), -1e9)) : nil }
        guard let x0 = index(rect.minX), let x1 = index(rect.maxX), let y0 = index(rect.minY), let y1 = index(rect.maxY),
              (Int(x1) - Int(x0) + 1) * (Int(y1) - Int(y0) + 1) <= Self.spread else { return nil }
        return (x0...x1, y0...y1)
    }

    @discardableResult mutating func insert(_ rect: CGRect) -> Int {
        let index = rects.count
        rects.append(rect)
        visited.append(0)
        guard let span = span(rect) else { wide.append(index); return index }
        for x in span.x { for y in span.y { cells[Cell(x: x, y: y), default: []].append(index) } }
        return index
    }

    /// Every rect sharing a cell with `rect`, once each, and every wide rect. Some may not intersect it.
    mutating func near(_ rect: CGRect) -> [Int] {
        guard let span = span(rect) else { return Array(rects.indices) }
        epoch += 1
        var found: [Int] = []
        func take(_ index: Int) { if visited[index] != epoch { visited[index] = epoch; found.append(index) } }
        for x in span.x { for y in span.y { cells[Cell(x: x, y: y)]?.forEach(take) } }
        wide.forEach(take)
        return found
    }
}

/// The rules that turn raw text boxes, shape boxes and unlabeled accessibility frames into one list a model can number.
enum RegionMerge {
    /// Two boxes of one kind overlapping at least this much are one.
    static let duplicateIoU: CGFloat = 0.6
    /// A shape that sits at least this much inside one text box is a letter, not a control.
    static let glyphInText: CGFloat = 0.5
    /// A text box belongs to a control when at least this much of it is inside it.
    static let textInside: CGFloat = 0.6
    /// A control adopts text as its label only while it is label-sized: at most this many times the text's area (unmeasured), and at most `adoptedLines` lines of it.
    static let adoptRatio: CGFloat = 30
    static let adoptedLines = 3
    /// A box belongs to a control when at least this much of it is inside it.
    static let parentInside: CGFloat = 0.9

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.overlapArea(b)
        let union = a.area + b.area - shared
        return union > 0 ? shared / union : 0
    }

    /// Boxes already named by an accessibility row dropped, letters dropped, duplicates dropped, label-sized controls given the text inside them, containers linked as parents, all in reading
    /// order. O(n log n) for n regions with a bounded number of boxes near any one point, since every pass asks a grid for the few neighbours; a window-sized box is checked against all n, once.
    static func merge(_ regions: [Region], excluding named: [CGRect] = []) -> [Region] {
        let usable = regions.filter { $0.box.width >= 1 && $0.box.height >= 1 && $0.box.origin.x.isFinite && $0.box.origin.y.isFinite }
        return linked(inReadingOrder(adopted(deduped(unlettered(unnamed(usable, named))))))
    }

    /// Controls that are an already named frame, and text inside one, are that row's, not new elements.
    private static func unnamed(_ items: [Region], _ named: [CGRect]) -> [Region] {
        guard !named.isEmpty else { return items }
        var grid = RectGrid(sizedFor: named)
        named.forEach { grid.insert($0) }
        return items.filter { item in
            item.ax != nil || !grid.near(item.box).contains {
                item.kind == .control ? iou(item.box, grid.rects[$0]) >= duplicateIoU : item.box.overlapArea(grid.rects[$0]) >= textInside * item.box.area
            }
        }
    }

    private static func unlettered(_ items: [Region]) -> [Region] {
        var texts = RectGrid(cell: 32)
        for item in items where item.kind == .text { texts.insert(item.box) }
        guard !texts.rects.isEmpty else { return items }
        return items.filter { item in
            guard item.glyph else { return true }
            return !texts.near(item.box).contains { item.box.overlapArea(texts.rects[$0]) >= glyphInText * item.box.area }
        }
    }

    private static func deduped(_ items: [Region]) -> [Region] {
        var grid = RectGrid(sizedFor: items.map(\.box))
        items.forEach { grid.insert($0.box) }
        // The best box of a group survives and takes the label or accessibility token the others had.
        let order = items.indices.sorted { a, b in
            let (x, y) = (items[a], items[b])
            return (y.ax != nil ? 1 : 0, y.label.count, y.box.area, a) < (x.ax != nil ? 1 : 0, x.label.count, x.box.area, b)
        }
        var out = items, gone = [Bool](repeating: false, count: items.count)
        for i in order where !gone[i] {
            for j in grid.near(items[i].box) where j != i && !gone[j] && items[j].kind == items[i].kind && iou(items[i].box, items[j].box) >= duplicateIoU {
                gone[j] = true
                if out[i].label.isEmpty { out[i].label = items[j].label }
                if out[i].ax == nil { out[i].ax = items[j].ax }
            }
        }
        return out.indices.filter { !gone[$0] }.map { out[$0] }
    }

    /// Text inside a label-sized control becomes the control's label and is not listed again. Text in a larger box stays its own row, under that box as its parent.
    private static func adopted(_ items: [Region]) -> [Region] {
        var controls = RectGrid(cell: 32), ids: [Int] = []
        for (index, item) in items.enumerated() where item.kind == .control { controls.insert(item.box); ids.append(index) }
        guard !ids.isEmpty else { return items }
        var inside: [Int: [Int]] = [:]
        for (index, item) in items.enumerated() where item.kind == .text {
            let holder = controls.near(item.box).map { ids[$0] }.filter { items[$0].label.isEmpty && items[$0].box.overlapArea(item.box) >= textInside * item.box.area }
                .min { items[$0].box.area < items[$1].box.area }
            if let holder { inside[holder, default: []].append(index) }
        }
        var out = items, taken = Set<Int>()
        for (control, texts) in inside {
            let lines = texts.sorted { (items[$0].box.minY, items[$0].box.minX) < (items[$1].box.minY, items[$1].box.minX) }
            guard lines.count <= adoptedLines, items[control].box.area <= adoptRatio * lines.reduce(0, { $0 + items[$1].box.area }) else { continue }
            out[control].label = lines.map { items[$0].label }.joined(separator: " ")
            taken.formUnion(lines)
        }
        return out.indices.filter { !taken.contains($0) }.map { out[$0] }
    }

    /// Rows of about one text height, left to right in each. O(n log n).
    private static func inReadingOrder(_ items: [Region]) -> [Region] {
        let heights = items.map(\.box.height).sorted()
        let band = max(8, heights.isEmpty ? 8 : heights[heights.count / 2])
        func row(_ region: Region) -> Int { Int((region.box.midY / band).rounded(.down)) }
        return items.sorted { (row($0), $0.box.minX) < (row($1), $1.box.minX) }
    }

    private static func linked(_ items: [Region]) -> [Region] {
        var grid = RectGrid(sizedFor: items.map(\.box))
        items.forEach { grid.insert($0.box) }
        var out = items
        for (index, item) in items.enumerated() {
            out[index].parent = grid.near(item.box).filter {
                $0 != index && items[$0].kind == .control && items[$0].box.area > item.box.area && item.box.overlapArea(items[$0].box) >= parentInside * item.box.area
            }.min { items[$0].box.area < items[$1].box.area }
        }
        return out
    }
}
