import RDesign
import SwiftUI

/// The transcript dissolves under the glass header instead of ending at a hard edge: the page color, solid behind the status bar and header, fading out below them.
/// Reduce Transparency keeps the header's band opaque and shortens the fade.
struct HeaderScrim: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let page = Color(uiColor: .systemBackground)
        LinearGradient(
            stops: [.init(color: page, location: 0), .init(color: page.opacity(reduceTransparency ? 1 : RickOpacity.outline), location: 0.6), .init(color: page.opacity(0), location: 1)],
            startPoint: .top, endPoint: .bottom)
            .padding(.bottom, -RickSize.fadeEdge)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
