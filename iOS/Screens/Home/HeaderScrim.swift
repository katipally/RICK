import RDesign
import SwiftUI

/// The transcript dissolves under the glass header instead of ending at a hard edge: the page color, solid behind the status bar and the whole header, fading out just below it.
/// Reduce Transparency shortens the fade.
struct HeaderScrim: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let page = Color(uiColor: .systemBackground)
        VStack(spacing: 0) {
            page
            LinearGradient(colors: [page, page.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: reduceTransparency ? RickSpacing.sm : RickSize.fadeEdge)
        }
        .padding(.bottom, -(reduceTransparency ? RickSpacing.sm : RickSize.fadeEdge))
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
