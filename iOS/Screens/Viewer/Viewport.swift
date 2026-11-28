import CoreGraphics

/// Where a picture sits in a view: `view = content * scale + offset`. Zoom is a multiple of the fit scale, which shows all of the content, so a resize or a rotation keeps the zoom.
/// Every move returns a new value, and `offset` is clamped when read: content larger than the view covers it, smaller content is centered.
struct Viewport: Equatable {
    static let maxZoom: CGFloat = 4

    var container: CGSize
    /// The content's size in points at 1:1.
    var content: CGSize
    private(set) var zoom: CGFloat = 1
    private var origin = CGPoint.zero

    init(container: CGSize, content: CGSize) { (self.container, self.content) = (container, content) }

    var fit: CGFloat { content.width > 0 && content.height > 0 ? min(container.width / content.width, container.height / content.height) : 1 }
    var scale: CGFloat { fit * zoom }
    var size: CGSize { CGSize(width: content.width * scale, height: content.height * scale) }
    var offset: CGPoint { CGPoint(x: Self.clamped(origin.x, shown: size.width, room: container.width), y: Self.clamped(origin.y, shown: size.height, room: container.height)) }

    func zoomed(by factor: CGFloat, about anchor: CGPoint) -> Viewport { zoomed(to: zoom * factor, about: anchor) }

    func panned(by translation: CGSize) -> Viewport {
        var next = self
        next.origin = CGPoint(x: offset.x + translation.width, y: offset.y + translation.height)
        return next
    }

    /// Fit goes to 1:1, anything zoomed goes back to fit. A frame already near 1:1 would not change, so the tap asks for at least twice fit.
    func toggled(about anchor: CGPoint) -> Viewport { zoomed(to: zoom > 1 ? 1 : max(2, 1 / fit), about: anchor) }

    /// The point under `anchor` stays under it.
    private func zoomed(to target: CGFloat, about anchor: CGPoint) -> Viewport {
        guard scale > 0 else { return self }
        var next = self
        next.zoom = min(max(target, 1), Self.maxZoom)
        let ratio = next.scale / scale
        next.origin = CGPoint(x: anchor.x - (anchor.x - offset.x) * ratio, y: anchor.y - (anchor.y - offset.y) * ratio)
        return next
    }

    private static func clamped(_ origin: CGFloat, shown: CGFloat, room: CGFloat) -> CGFloat {
        shown <= room ? (room - shown) / 2 : min(0, max(room - shown, origin))
    }
}
