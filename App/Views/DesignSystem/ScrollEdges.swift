import SwiftUI

extension View {
    /// The one edge treatment for a scrolling surface in the panel. Content fades out under the top edge once it has scrolled beneath it and
    /// under the bottom edge while more lies below, and it is clipped to a continuous rounded shape that follows the panel's curved bottom.
    /// Apply it to the `ScrollView` itself.
    func rickScrollEdges() -> some View {
        modifier(RickScrollEdges())
    }
}

private struct RickScrollEdges: ViewModifier {
    /// How far content has scrolled past each edge, from nothing to the whole fade height.
    private struct Reach: Equatable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
    }

    @State private var reach = Reach()
    @Environment(\.displayScale) private var displayScale
    @Environment(\.rickContentHidden) private var hidden

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Reach.self) { [pixel = 1 / displayScale, hidden] geometry in
                // Out of sight the content is still being resized, and following each pass only churns the mask.
                guard !hidden else { return Reach() }
                // Whole device pixels, so sub-pixel drift while content streams in or the panel resizes never reads as a new value, and never rebuilds the mask.
                func snapped(_ distance: CGFloat) -> CGFloat { (min(max(distance, 0), RickSize.fadeEdge) / pixel).rounded() * pixel }
                let above = geometry.contentOffset.y + geometry.contentInsets.top
                let below = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.contentOffset.y - geometry.containerSize.height
                return Reach(top: snapped(above), bottom: snapped(below))
            } action: { _, now in
                reach = now
            }
            .mask {
                VStack(spacing: 0) {
                    edge(reach.top, from: .top)
                    Color.black
                    edge(reach.bottom, from: .bottom)
                }
                .clipShape(RoundedRectangle(cornerRadius: NotchMetrics.scrollRadius, style: .continuous))
            }
    }

    /// Clear at the edge by the share of the fade the content has crossed, opaque at the fade's inner end.
    private func edge(_ amount: CGFloat, from start: UnitPoint) -> some View {
        let edgeAlpha = 1 - amount / RickSize.fadeEdge
        let end = UnitPoint(x: 0.5, y: 1 - start.y)
        return LinearGradient(colors: [.black.opacity(edgeAlpha), .black], startPoint: start, endPoint: end)
            .frame(height: RickSize.fadeEdge)
    }
}
