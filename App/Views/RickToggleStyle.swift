import SwiftUI

/// A label with a liquid glass switch at its trailing end. The thumb's leading edge crosses on the tight tier and the trailing
/// edge follows on the responsive one, so the thumb stretches during travel and gathers in as it lands.
struct RickToggleStyle: ToggleStyle {
    /// False for a switch beside its own text: the label stays out of the layout and the switch takes only its own width.
    var showsLabel = true

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(alignment: .center, spacing: RickSpacing.md) {
                if showsLabel { configuration.label.frame(maxWidth: .infinity, alignment: .leading) }
                RickSwitch(isOn: configuration.isOn)
            }
            .rickHitTarget()
            #if os(macOS)
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

private struct RickSwitch: View {
    let isOn: Bool
    @State private var lower: CGFloat
    @State private var upper: CGFloat
    @State private var movingUp = true
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    private static let thumb = RickSize.switchTrack.height - 2 * RickSize.switchInset

    init(isOn: Bool) {
        self.isOn = isOn
        let edges = Self.rest(isOn)
        _lower = State(initialValue: edges.lower)
        _upper = State(initialValue: edges.upper)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(isOn ? Color.rickAccent : Color.rickSurfaceActive)
                .overlay(Capsule().strokeBorder(Color.rickStroke))
                .rickAnimation(.snap, value: isOn)
            RickEdge(value: lower) { lo in
                RickEdge(value: upper) { hi in
                    Capsule().fill(isOn ? Color.rickOnSystemAccent : Color.rickOnAccent).frame(width: max(hi - lo, 0), height: Self.thumb).offset(x: direction == .rightToLeft ? -lo : lo)
                }.animation(RickMotion.edge(leading: movingUp, reduceMotion: reduceMotion), value: upper)
            }.animation(RickMotion.edge(leading: !movingUp, reduceMotion: reduceMotion), value: lower)
        }
        .frame(width: RickSize.switchTrack.width, height: RickSize.switchTrack.height)
        .opacity(isEnabled ? 1 : RickOpacity.disabled)
        .onChange(of: isOn) { _, on in
            let edges = Self.rest(on)
            movingUp = edges.lower > lower
            lower = edges.lower
            upper = edges.upper
        }
        .accessibilityHidden(true)
    }

    private static func rest(_ on: Bool) -> (lower: CGFloat, upper: CGFloat) {
        let inset = RickSize.switchInset, end = RickSize.switchTrack.width - inset
        return on ? (end - thumb, end) : (inset, inset + thumb)
    }
}

/// One edge of a moving shape, animated on its own. Two nested give each edge its own animation, where one view
/// holding both would animate them as a single value.
struct RickEdge<Content: View>: View, Animatable {
    var value: CGFloat
    @ViewBuilder let content: (CGFloat) -> Content

    nonisolated var animatableData: CGFloat {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}
