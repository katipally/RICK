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

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Reach.self) { geometry in
                let fade = RickSize.fadeEdge
                let above = geometry.contentOffset.y + geometry.contentInsets.top
                let below = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.contentOffset.y - geometry.containerSize.height
                return Reach(top: min(max(above, 0), fade), bottom: min(max(below, 0), fade))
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
