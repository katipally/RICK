import SwiftUI

extension EnvironmentValues {
    /// The content is out of sight (the notch is closed), so animations that only decorate it and polling that only feeds it stop.
    @Entry var rickContentHidden = false
}

/// A dark band sweeps across primary text on a clock shared by every instance, so they stay in phase. The band is faint so the dip keeps 4.5:1 against the pill over a white backdrop.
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
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: hidden || scrolledAway)) { context in
                        let period = 1.6
                        let progress = CGFloat(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period)
                        GeometryReader { geo in
                            let width = geo.size.width
                            LinearGradient(colors: [.clear, .black.opacity(0.14), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: max(44, width * 0.5))
                                .offset(x: -width * 0.5 + width * 1.5 * progress)
                        }
                        .mask(styled.foregroundStyle(.white))
                    }
                    .accessibilityHidden(true)
                }
        }
    }
}
