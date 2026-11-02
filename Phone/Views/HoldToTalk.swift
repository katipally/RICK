import SwiftUI

/// Press and hold, speak, let go. Sliding left before letting go cancels. A press with VoiceOver on toggles instead, since holding is not possible there.
private struct HoldToTalk: ViewModifier {
    let begin: () -> Void
    let end: (_ cancelled: Bool) -> Void
    @State private var held = false
    @State private var cancelling = false
    @ScaledMetric private var slideAway = 80

    func body(content: Content) -> some View {
        content
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if !held { held = true; begin() }
                    cancelling = drag.translation.width < -slideAway
                }
                .onEnded { _ in
                    held = false
                    end(cancelling)
                    cancelling = false
                })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: held ? "Stop dictating" : "Dictate") {
                held.toggle()
                if held { begin() } else { end(false) }
            }
            .sensoryFeedback(.impact, trigger: held)
    }
}

extension View {
    func holdToTalk(begin: @escaping () -> Void, end: @escaping (_ cancelled: Bool) -> Void) -> some View {
        modifier(HoldToTalk(begin: begin, end: end))
    }
}

/// The sound level as bars, and nothing else: what is being said is shown only once it is inserted.
struct WavesView: View {
    let levels: [Float]
    @ScaledMetric(relativeTo: .body) private var bar = 5
    @ScaledMetric(relativeTo: .body) private var height = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                Capsule().fill(.tint).frame(width: bar, height: max(bar, height * CGFloat(level)))
                if index < levels.count - 1 { Spacer(minLength: 2) }
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: levels)
        .accessibilityHidden(true)
    }
}
