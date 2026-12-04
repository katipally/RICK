import SwiftUI

/// A message bubble: a continuous rounded rectangle that, with `tail`, flicks its trailing bottom corner out past the trailing edge by `reach`.
/// The radius shrinks to half the height, so one line reads as a pill and any number of wrapped lines keep the same corners.
struct ChatBubbleShape: Shape {
    var tail: Bool
    var radius = Self.cornerRadius

    /// Messages' corner on the Mac, a little under `RickRadius.panel`.
    static let cornerRadius: CGFloat = 18
    /// How far the tail sticks out of the rectangle it is drawn in; a row that wants the tail inside its bounds pads by this much.
    static let reach: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: r)
        if tail {
            let t = Self.reach
            let tip = CGPoint(x: rect.maxX + t, y: rect.maxY)
            let join = CGPoint(x: max(rect.minX + r, rect.maxX - 2.5 * t), y: rect.maxY)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addCurve(to: tip,
                          control1: CGPoint(x: rect.maxX, y: rect.maxY - r * 0.2),
                          control2: CGPoint(x: rect.maxX + t * 0.3, y: rect.maxY - r * 0.05))
            // The second control sits level with the bottom edge, so the curl leaves along it with no kink where the straight edge begins.
            path.addCurve(to: join,
                          control1: CGPoint(x: rect.maxX, y: rect.maxY + 0.2 * t),
                          control2: CGPoint(x: (join.x + rect.maxX) / 2, y: rect.maxY))
        } else {
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: r)
        }
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: r)
        path.closeSubpath()
        return path
    }
}
