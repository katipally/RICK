import CoreGraphics
import Foundation

/// Where an item sits. Every coordinate is in global Quartz points: the origin is the top-left of the primary display, y grows downward,
/// and other displays can sit at negative values. These are the points the accessibility API and the driver's `get_window_state` element frames use.
public enum BoardAnchor: Sendable, Equatable {
    case rect(CGRect)
    case point(CGPoint)
    /// The frame of the focused UI element of the app the person was using, read when the item is drawn.
    case focusedElement
    /// Near the mouse, on the display that holds it, read when the item is drawn.
    case cursor
    /// The middle of the display that holds the mouse, read when the item is drawn.
    case screen
    /// An element that may move: the item sits on `frame` when drawn, then the board asks `locate` for the element's rect and follows it.
    case element(ElementFollow)
}

/// A way to find one UI element again. Equal when the id is the same, so a closure never has to be compared.
public struct ElementFollow: Sendable, Equatable {
    public let id = UUID()
    /// Where the element was when this was made, in global Quartz points.
    public let frame: CGRect
    /// The element's rect now, or nil when it cannot be read. It runs off the main actor and must be bounded, since the board asks every 100 ms.
    public let locate: @Sendable () async -> CGRect?

    public init(frame: CGRect, locate: @escaping @Sendable () async -> CGRect?) { self.frame = frame; self.locate = locate }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Where a text panel's Insert button writes.
public enum BoardTarget: String, Sendable, Equatable {
    /// The UI element that was focused when the panel was drawn, so Insert still lands there after the focus moves on.
    case focusedElement
    /// A panel with no destination: Insert is hidden and only Copy remains.
    case none
}

public enum BoardInsertMode: String, Sendable, Equatable {
    /// At the caret; a selection is kept and the text goes after it.
    case insert
    case replaceAll
    /// Over the selection, or at the caret when there is none.
    case replaceSelection
}

public enum BoardColor: String, Sendable, Equatable { case red, orange, yellow, green, blue, purple }

public struct BoardItem: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case arrow, box, circle, line, freehand, label, panel, image

        /// Ink is drawn straight on the screen with no window of its own; panels and images are cards.
        public var isInk: Bool { self != .panel && self != .image }
    }

    /// Drawing an item with an id that is already on the board replaces it. Empty means the board assigns one.
    public var id: String
    public var kind: Kind
    /// What the item points at, outlines, circles, underlines or sits beside. For an arrow without `to`, the arrow's head touches this anchor.
    public var anchor: BoardAnchor
    /// Arrows and lines. With it, the item runs from `anchor` to `to`, and an arrow's head is at `to`. Without it, an arrow's head is at
    /// `anchor` and its tail extends toward the middle of that display, so it never leaves the screen; a line underlines `anchor`.
    public var to: BoardAnchor?
    /// Freehand only: the stroke runs through these, in global Quartz points.
    public var points: [CGPoint]
    public var color: BoardColor
    /// A heading on a panel or image card.
    public var title: String?
    /// The body of a panel, the caption under an image, or ink words: a label's text, or a note beside an arrow, box, circle or line.
    public var text: String?
    /// Local file path of an image card. A card whose file is missing shows a placeholder and keeps looking for it.
    public var imagePath: String?
    /// Panels only. Nil means `.none`.
    public var target: BoardTarget?
    public var insertMode: BoardInsertMode
    /// Set by the board on every draw, so a redraw of the same id restarts what the item keeps retrying, such as waiting for an image file.
    public internal(set) var generation = 0

    public init(id: String = "", kind: Kind, anchor: BoardAnchor, to: BoardAnchor? = nil, points: [CGPoint] = [], color: BoardColor = .red,
                title: String? = nil, text: String? = nil, imagePath: String? = nil, target: BoardTarget? = nil, insertMode: BoardInsertMode = .insert) {
        self.id = id; self.kind = kind; self.anchor = anchor; self.to = to; self.points = points; self.color = color; self.title = title; self.text = text
        self.imagePath = imagePath; self.target = target; self.insertMode = insertMode
    }
}

/// Pure screen math in global Quartz points, so it can be reasoned about without a display.
enum BoardGeometry {
    static let gap: CGFloat = 8
    /// How far around the mouse a cursor anchor reaches, so a chip beside it clears the pointer glyph.
    static let cursorReach: CGFloat = 16
    /// Share of the shorter display side an arrow without `to` extends.
    static let arrowShare: CGFloat = 0.1
    static let widthShare: CGFloat = 0.35
    static let heightShare: CGFloat = 0.5
    /// How much farther than its rect a circle reaches on each side, so a circle around a rect clears its corners.
    static let circleGrowth: CGFloat = 0.2
    /// Space between a rect's bottom edge and the underline drawn under it.
    static let underlineGap: CGFloat = 2
    /// Ink sizes follow the shorter side of the display, down to these minimums.
    static let strokeShare: CGFloat = 0.0045, minimumStroke: CGFloat = 3
    static let fontShare: CGFloat = 0.022, minimumFont: CGFloat = 14
    /// Share of the display width ink text wraps at.
    static let inkTextShare: CGFloat = 0.25
    static let pillMargin: CGFloat = 12

    /// Shortest side of a box, so a box on a point is still visible.
    static let minimumSide: CGFloat = 16
    /// Share of the shorter display side a box or circle takes when it has no element to surround: on a point, the cursor or the screen.
    static let shapeShare: CGFloat = 0.1

    static func isFinite(_ rect: CGRect) -> Bool { [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) }

    /// The area an anchor covers; a point covers none. An anchor that was never resolved, or holds NaN, covers none at the origin.
    static func frame(of anchor: BoardAnchor) -> CGRect {
        switch anchor {
        case .rect(let rect): isFinite(rect) ? rect.standardized : .zero
        case .point(let point): point.x.isFinite && point.y.isFinite ? CGRect(origin: point, size: .zero) : .zero
        case .element(let follow): isFinite(follow.frame) ? follow.frame.standardized : .zero
        case .focusedElement, .cursor, .screen: .zero
        }
    }

    static func minimumBox(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: min(0, (rect.width - minimumSide) / 2), dy: min(0, (rect.height - minimumSide) / 2))
    }

    /// Where a line from the middle of `rect` toward `target` leaves `rect`; `target` itself when it is inside.
    static func edgePoint(of rect: CGRect, toward target: CGPoint) -> CGPoint {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let dx = target.x - center.x, dy = target.y - center.y
        guard dx != 0 || dy != 0 else { return center }
        let t = min(dx == 0 ? .infinity : rect.width / 2 / abs(dx), dy == 0 ? .infinity : rect.height / 2 / abs(dy), 1)
        return CGPoint(x: center.x + dx * t, y: center.y + dy * t)
    }

    /// The segment between two rects, edge to edge; nil when they touch.
    private static func link(_ from: CGRect, _ to: CGRect) -> (CGPoint, CGPoint)? {
        let tail = edgePoint(of: from, toward: CGPoint(x: to.midX, y: to.midY)), tip = edgePoint(of: to, toward: CGPoint(x: from.midX, y: from.midY))
        return hypot(tip.x - tail.x, tip.y - tail.y) >= 1 ? (tail, tip) : nil
    }

    /// The head and tail of an arrow. `screen` is the display the arrow belongs to.
    static func arrow(from: CGRect, to: CGRect?, on screen: CGRect) -> (tail: CGPoint, tip: CGPoint) {
        if let to, let ends = link(from, to) { return ends }
        let center = CGPoint(x: from.midX, y: from.midY)
        var dx = screen.midX - center.x, dy = screen.midY - center.y
        let norm = hypot(dx, dy)
        if norm < 1 { dx = 1; dy = 1 } else { dx /= norm; dy /= norm }
        let length = min(screen.width, screen.height) * arrowShare
        let far = CGPoint(x: center.x + dx * (max(from.width, from.height) / 2 + length), y: center.y + dy * (max(from.width, from.height) / 2 + length))
        let tip = edgePoint(of: from, toward: far)
        return (CGPoint(x: tip.x + dx * length, y: tip.y + dy * length), tip)
    }

    /// The two ends of a line: edge to edge with `to`, else along the bottom of `from`.
    static func line(from: CGRect, to: CGRect?) -> (CGPoint, CGPoint) {
        if let to, let ends = link(from, to) { return ends }
        let under = minimumBox(from), y = under.maxY + underlineGap
        return (CGPoint(x: under.minX, y: y), CGPoint(x: under.maxX, y: y))
    }

    /// An ellipse around `rect`, never smaller than a minimum box.
    static func circle(around rect: CGRect) -> CGRect {
        let box = minimumBox(rect)
        return box.insetBy(dx: -box.width * circleGrowth, dy: -box.height * circleGrowth)
    }

    static func bounds(of points: [CGPoint]) -> CGRect {
        let box = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        return box.isNull ? .zero : box
    }

    static func shapeSide(on display: CGSize) -> CGFloat { max(minimumSide, min(display.width, display.height) * shapeShare) }
    static func strokeWidth(on display: CGSize) -> CGFloat { max(minimumStroke, min(display.width, display.height) * strokeShare) }
    static func fontSize(on display: CGSize) -> CGFloat { max(minimumFont, min(display.width, display.height) * fontShare) }

    private static func clamped(_ origin: CGPoint, of size: CGSize, in area: CGRect) -> CGPoint {
        CGPoint(x: min(max(origin.x, area.minX), max(area.minX, area.maxX - size.width)),
                y: min(max(origin.y, area.minY), max(area.minY, area.maxY - size.height)))
    }

    /// Top-left origin for ink text of `size`, by what it goes with: beyond an arrow's tail, beside a label's anchor, else centered above
    /// the shape (below when there is no room above), always inside `area`.
    static func textOrigin(of size: CGSize, for form: BoardShape.Form, in area: CGRect) -> CGPoint {
        func above(_ rect: CGRect) -> CGPoint {
            let top = CGPoint(x: rect.midX - size.width / 2, y: rect.minY - gap - size.height)
            return clamped(top.y >= area.minY ? top : CGPoint(x: top.x, y: rect.maxY + gap), of: size, in: area)
        }
        switch form {
        case .arrow(let tail, let tip):
            let length = hypot(tail.x - tip.x, tail.y - tip.y)
            let (ux, uy) = length < 1 ? (CGFloat(0), CGFloat(-1)) : ((tail.x - tip.x) / length, (tail.y - tip.y) / length)
            let reach = min(ux == 0 ? .infinity : size.width / 2 / abs(ux), uy == 0 ? .infinity : size.height / 2 / abs(uy)) + gap
            return clamped(CGPoint(x: tail.x + ux * reach - size.width / 2, y: tail.y + uy * reach - size.height / 2), of: size, in: area)
        case .box(let rect), .circle(let rect): return above(rect)
        case .line(let a, let b): return above(bounds(of: [a, b]))
        case .freehand(let points): return above(bounds(of: points))
        case .label(let anchor): return origin(of: size, beside: anchor, in: area)
        }
    }

    /// The rect a form's text goes with.
    private static func subject(of form: BoardShape.Form) -> CGRect {
        switch form {
        case .arrow(let tail, let tip): bounds(of: [tail, tip])
        case .box(let rect), .circle(let rect), .label(let rect): rect
        case .line(let a, let b): bounds(of: [a, b])
        case .freehand(let points): bounds(of: points)
        }
    }

    /// `textOrigin`, moved off the rects in `taken` (the text already placed): else above, below, left or right of what it goes with, else down in steps of its own height until a gap is
    /// found. With no gap in `area`, the first choice stays. O(taken x (4 + area height / text height)).
    static func textOrigin(of size: CGSize, for form: BoardShape.Form, in area: CGRect, avoiding taken: [CGRect]) -> CGPoint {
        let first = textOrigin(of: size, for: form, in: area)
        func clear(_ origin: CGPoint) -> Bool {
            let rect = CGRect(origin: origin, size: size).insetBy(dx: -gap / 2, dy: -gap / 2)
            return !taken.contains { $0.intersects(rect) }
        }
        guard !clear(first) else { return first }
        let subject = subject(of: form)
        let sides = [CGPoint(x: subject.midX - size.width / 2, y: subject.minY - gap - size.height), CGPoint(x: subject.midX - size.width / 2, y: subject.maxY + gap),
                     CGPoint(x: subject.minX - gap - size.width, y: subject.midY - size.height / 2), CGPoint(x: subject.maxX + gap, y: subject.midY - size.height / 2)]
            .map { clamped($0, of: size, in: area) }
        if let side = sides.first(where: { clear($0) && !CGRect(origin: $0, size: size).intersects(subject) }) { return side }
        var origin = first
        while origin.y + size.height + gap + size.height <= area.maxY {
            origin.y += size.height + gap
            if clear(origin) { return origin }
        }
        return first
    }

    /// Where each shape's text goes, in draw order, each clear of the text before it. `sizes` are the measured text sizes by shape id; a shape without one is left out.
    static func textOrigins(for shapes: [BoardShape], sizes: [String: CGSize], in area: CGRect) -> [String: CGPoint] {
        var taken: [CGRect] = [], origins: [String: CGPoint] = [:]
        for shape in shapes {
            guard shape.text != nil, let size = sizes[shape.id], size != .zero else { continue }
            let origin = textOrigin(of: size, for: shape.form, in: area, avoiding: taken)
            origins[shape.id] = origin
            taken.append(CGRect(origin: origin, size: size))
        }
        return origins
    }

    /// Bottom-right of `area`, `pillMargin` in from the edges.
    static func cornerOrigin(of size: CGSize, in area: CGRect) -> CGPoint {
        clamped(CGPoint(x: area.maxX - size.width - pillMargin, y: area.maxY - size.height - pillMargin), of: size, in: area)
    }

    /// Top-left origin for a `size` box beside `anchor`: below it, else above, else to its right, else to its left, kept inside `area`.
    /// With no side clear, the box overlaps the anchor at the nearest spot inside `area`.
    static func origin(of size: CGSize, beside anchor: CGRect, in area: CGRect) -> CGPoint {
        func clamped(_ p: CGPoint) -> CGPoint { Self.clamped(p, of: size, in: area) }
        let below = clamped(CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + gap))
        if below.y + size.height <= area.maxY, below.y >= anchor.maxY { return below }
        let above = clamped(CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - gap - size.height))
        if above.y >= area.minY, above.y + size.height <= anchor.minY { return above }
        let right = clamped(CGPoint(x: anchor.maxX + gap, y: anchor.midY - size.height / 2))
        if right.x + size.width <= area.maxX, right.x >= anchor.maxX { return right }
        let left = clamped(CGPoint(x: anchor.minX - gap - size.width, y: anchor.midY - size.height / 2))
        if left.x >= area.minX, left.x + size.width <= anchor.minX { return left }
        return below
    }
}
