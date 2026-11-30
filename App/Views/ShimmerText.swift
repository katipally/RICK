import SwiftUI

extension EnvironmentValues {
    /// The content is out of sight (the notch is closed), so animations that only decorate it and polling that only feeds it stop.
    @Entry var rickContentHidden = false
}

/// Primary text whose brightness breathes uniformly, with a faint white glow breathing along. A changed `text` blurs the old label out, then blurs the new one in word by word.
/// The new text is laid out at once, so its width is final the moment it changes and only drawing is animated. It stops breathing while hidden or scrolled out of view. Static primary text under Reduce Motion, where a changed `text` cross-fades.
struct ShimmerText: View {
    let text: String
    var font: Font = .rickCaption.weight(.medium)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rickContentHidden) private var hidden
    @State private var scrolledAway = false
    @State private var leaving: String?

    var body: some View {
        content
            .onScrollVisibilityChange { scrolledAway = !$0 }
            .accessibilityLabel(text)
    }

    @ViewBuilder private var content: some View {
        if reduceMotion {
            ZStack {
                Text(text).font(font).foregroundStyle(Color.rickTextPrimary).id(text).transition(.opacity)
            }
            .rickAnimation(RickMotion.content, value: text)
        } else {
            let running = !(hidden || scrolledAway)
            WordReveal(text: text, font: font, animate: !hidden)
                .id(text)
                .overlay(alignment: .leading) {
                    if let leaving {
                        FadingOut(text: leaving, font: font).id(leaving).accessibilityHidden(true)
                    }
                }
                .modifier(Breathing(running: running))
                .onChange(of: text) { old, _ in if running { leaving = old } }
                .task(id: leaving) {
                    guard leaving != nil else { return }
                    do {
                        try await Task.sleep(for: .seconds(RickMotion.StatusLabel.outDuration))
                        leaving = nil
                    } catch {}
                }
        }
    }
}

/// Opacity is a function of the clock, so no transaction, layout pass or identity change can stall it. Stopped, it holds at rest.
private struct Breathing: ViewModifier {
    let running: Bool
    private let activity = RickActivity.shared

    func body(content: Content) -> some View {
        let running = running && !activity.dormant && !activity.lowPower
        let glowing = content.shadow(color: .white.opacity(RickMotion.StatusLabel.glowOpacity), radius: RickMotion.StatusLabel.glowRadius)
        TimelineView(.animation(minimumInterval: RickMotion.StatusLabel.breathFrameInterval, paused: !running)) { context in
            let swell = 0.5 - 0.5 * cos(2 * Double.pi * context.date.timeIntervalSinceReferenceDate / RickMotion.StatusLabel.breathPeriod)
            let low = RickMotion.StatusLabel.breathLow, high = RickMotion.StatusLabel.breathHigh
            glowing
                .opacity(running ? low + (high - low) * swell : RickMotion.StatusLabel.rest)
        }
    }
}

private struct FadingOut: View {
    let text: String
    let font: Font
    @State private var gone = false

    var body: some View {
        Text(text).font(font).foregroundStyle(Color.rickTextPrimary)
            .blur(radius: gone ? RickMotion.StatusLabel.wordBlur : 0)
            .opacity(gone ? 0 : 1)
            .onAppear { withAnimation(.easeIn(duration: RickMotion.StatusLabel.outDuration)) { gone = true } }
    }
}

private struct WordKey: TextAttribute { let index: Int }

/// Each word is a run tagged with its index, so one Text keeps its natural layout and truncation while the renderer paints the words in turn.
private struct WordReveal: View {
    let text: String
    let font: Font
    let animate: Bool
    @State private var elapsed = 0.0

    var body: some View {
        let words = text.split(separator: " ")
        let tagged = words.enumerated().reduce(Text("")) { acc, word in
            let next = Text(word.offset == words.count - 1 ? word.element : "\(word.element) ").customAttribute(WordKey(index: word.offset))
            return Text("\(acc)\(next)")
        }
        tagged
            .font(font)
            .foregroundStyle(Color.rickTextPrimary)
            .textRenderer(WordRenderer(words: words.count, elapsed: elapsed))
            .onAppear {
                if animate { withAnimation(.linear(duration: RickMotion.StatusLabel.maxTotal)) { elapsed = RickMotion.StatusLabel.maxTotal } }
                else { elapsed = RickMotion.StatusLabel.maxTotal }
            }
    }
}

private struct WordRenderer: TextRenderer {
    let words: Int
    var elapsed: Double
    var animatableData: Double {
        get { elapsed }
        set { elapsed = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        typealias M = RickMotion.StatusLabel
        // The stagger shrinks for long labels so the last word lands by maxTotal.
        let stagger = words > 1 ? min(M.wordStagger, (M.maxTotal - M.outDuration - M.wordDuration) / Double(words - 1)) : 0
        for run in layout.flatMap({ $0 }) {
            let index = run[WordKey.self]?.index ?? words - 1
            let t = min(max((elapsed - M.outDuration - Double(index) * stagger) / M.wordDuration, 0), 1)
            var word = context
            if t < 1 {
                let eased = 1 - (1 - t) * (1 - t)
                word.opacity = eased
                word.addFilter(.blur(radius: (1 - eased) * M.wordBlur))
            }
            word.draw(run)
        }
    }
}
