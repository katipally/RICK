import SwiftUI

/// One still frame of Rick's mark: six dots on a ring, from the geometry in `MarkGeometry` (ring radius 24, dot radius 6.7 on a 100 point square). The mark itself animates with a timeline and a canvas, which a Live Activity does not run.
struct RickRing: Shape {
    func path(in rect: CGRect) -> Path {
        let ring = 24.0, dot = 6.7
        let unit = min(rect.width, rect.height) / (2 * (ring + dot))
        var path = Path()
        for index in 0 ..< 6 {
            let angle = -Double.pi / 2 + Double(index) * Double.pi / 3
            let center = CGPoint(x: rect.midX + ring * unit * cos(angle), y: rect.midY + ring * unit * sin(angle))
            path.addEllipse(in: CGRect(x: center.x - dot * unit, y: center.y - dot * unit, width: 2 * dot * unit, height: 2 * dot * unit))
        }
        return path
    }
}

struct RickGlyph: View {
    @ScaledMetric private var side: CGFloat

    init(side: CGFloat = 30) { _side = ScaledMetric(wrappedValue: side, relativeTo: .title3) }

    var body: some View {
        RickRing()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}
