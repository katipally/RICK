import SwiftUI

extension EnvironmentValues {
    /// The content is out of sight (the notch is closed), so animations that only decorate it and polling that only feeds it stop.
    @Entry var rickContentHidden = false
}

/// A dark band sweeps across primary text on a clock shared by every instance, so they stay in phase.
/// It stops ticking while hidden or scrolled out of view. Static under Reduce Motion. A changed `text` cross-fades.
struct ShimmerText: View {
    let text: String
    var font: Font = .rickCaption.weight(.medium)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rickContentHidden) private var hidden
    @State private var scrolledAway = false

    var body: some View {
        ZStack {
            label.id(text).transition(.opacity)
        }
        .onScrollVisibilityChange { scrolledAway = !$0 }
        .rickAnimation(RickMotion.content, value: text)
    }

    @ViewBuilder private var label: some View {
        let styled = Text(text).font(font)
        if reduceMotion {
            styled.foregroundStyle(Color.rickTextPrimary)
        } else {
            styled
                .foregroundStyle(Color.rickTextPrimary)
                .overlay {
                    TimelineView(.animation(minimumInterval: RickMotion.Shimmer.frameInterval, paused: hidden || scrolledAway)) { context in
                        let period = RickMotion.Shimmer.period
                        let progress = CGFloat(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period)
                        GeometryReader { geo in
                            let width = geo.size.width
                            LinearGradient(colors: [.clear, .black.opacity(RickMotion.Shimmer.dip), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: max(RickMotion.Shimmer.bandMin, width * RickMotion.Shimmer.bandShare))
                                .offset(x: -width * RickMotion.Shimmer.bandShare + width * 1.5 * progress)
                        }
                        .mask(styled.foregroundStyle(.white))
                    }
                    .accessibilityHidden(true)
                }
        }
    }
}
