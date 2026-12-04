import CoreGraphics

/// Where a picture sits in a view: `view = content * scale + offset`. Zoom is a multiple of the fit scale, which shows all of the content in the whole container, so a resize, a rotation
/// or a keyboard keeps the zoom. Bars and the keyboard cover parts of the container without shrinking it: they only shrink `visible`, which is where the content is centered and kept.
/// Every move returns a new value, and `offset` is clamped when read: content larger than `visible` covers it, smaller content is centered in it.
struct Viewport: Equatable {
    static let maxZoom: CGFloat = 4
    /// Least share of the container's height `visible` keeps, so a pointer always has somewhere to be.
    private static let leastVisible: CGFloat = 0.25

    /// How much of the container is covered, in points from its top and from its bottom.
    struct Covered: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
    }

    var container: CGSize
    /// The content's size in points at 1:1.
    var content: CGSize
    var covered = Covered()
    private(set) var zoom: CGFloat = 1
    /// Distance from the centered position, which is where the content sits at zoom 1.
    private var shift = CGPoint.zero

    init(container: CGSize, content: CGSize) { (self.container, self.content) = (container, content) }

    var fit: CGFloat { content.width > 0 && content.height > 0 ? min(container.width / content.width, container.height / content.height) : 1 }
    var scale: CGFloat { fit * zoom }
    var size: CGSize { CGSize(width: content.width * scale, height: content.height * scale) }

    var visible: CGRect {
        let room = max(container.height - covered.top - covered.bottom, container.height * Self.leastVisible)
        let top = max(min(covered.top, container.height - covered.bottom - room), 0)
        return CGRect(x: 0, y: top, width: container.width, height: min(room, container.height))
    }

    var offset: CGPoint {
        let (middle, room) = (centered, visible)
        return CGPoint(x: Self.clamped(middle.x + shift.x, shown: size.width, in: room.minX...room.maxX), y: Self.clamped(middle.y + shift.y, shown: size.height, in: room.minY...room.maxY))
    }

    private var centered: CGPoint {
        let room = visible
        return CGPoint(x: room.midX - size.width / 2, y: room.midY - size.height / 2)
    }

    /// The same view in another container, with other parts covered or other content.
    func adopting(_ other: Viewport) -> Viewport {
        var next = self
        (next.container, next.content, next.covered) = (other.container, other.content, other.covered)
        return next
    }

    func zoomed(by factor: CGFloat, about anchor: CGPoint) -> Viewport { zoomed(to: zoom * factor, about: anchor) }

    func panned(by translation: CGSize) -> Viewport {
        var next = self
        let start = offset
        next.shift = CGPoint(x: start.x - centered.x + translation.width, y: start.y - centered.y + translation.height)
        return next
    }

    /// The least move that brings `point`, in view coordinates, inside `visible` with `margin` to spare on every side.
    func revealing(_ point: CGPoint, margin: CGFloat) -> Viewport {
        let room = visible
        let (across, down) = (min(margin, room.width / 2), min(margin, room.height / 2))
        return panned(by: CGSize(width: Self.shortfall(point.x, room.minX + across, room.maxX - across), height: Self.shortfall(point.y, room.minY + down, room.maxY - down)))
    }

    /// Fit goes to 1:1, anything zoomed goes back to fit. A frame already near 1:1 would not change, so the tap asks for at least twice fit.
    func toggled(about anchor: CGPoint) -> Viewport { zoomed(to: zoom > 1 ? 1 : max(2, 1 / fit), about: anchor) }

    /// The point under `anchor` stays under it.
    private func zoomed(to target: CGFloat, about anchor: CGPoint) -> Viewport {
        guard scale > 0 else { return self }
        var next = self
        next.zoom = min(max(target, 1), Self.maxZoom)
        let ratio = next.scale / scale
        let start = offset
        let moved = CGPoint(x: anchor.x - (anchor.x - start.x) * ratio, y: anchor.y - (anchor.y - start.y) * ratio)
        next.shift = CGPoint(x: moved.x - next.centered.x, y: moved.y - next.centered.y)
        return next
    }

    private static func clamped(_ origin: CGFloat, shown: CGFloat, in room: ClosedRange<CGFloat>) -> CGFloat {
        shown <= room.upperBound - room.lowerBound ? (room.lowerBound + room.upperBound - shown) / 2 : min(room.lowerBound, max(room.upperBound - shown, origin))
    }

    /// How far `x` is outside `low...high`, signed toward the inside.
    private static func shortfall(_ x: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { max(low - x, 0) + min(high - x, 0) }
}
