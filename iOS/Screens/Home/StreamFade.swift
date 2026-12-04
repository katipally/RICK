import RDesign
import SwiftUI
import UIKit

extension View {
    /// The words of a reply that is still streaming come into focus as they arrive, with the same reveal the Mac draws. Settled text is drawn as plain text.
    func streamFade(streaming: Bool, text: String) -> some View {
        modifier(StreamFade(streaming: streaming, text: text))
    }
}

/// Needs the reveal's box, which is kept past the end of the stream until the last words have faded in.
private struct StreamFade: ViewModifier {
    let streaming: Bool
    let text: String
    @State private var box: RevealBox?
    @State private var fadeEnd = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The fastest the screen refreshes. Low Power Mode holds the display to the 60 the mark draws at, so the fade does not ask for more.
    @MainActor private static let displayRate = Double(UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }.first ?? 60)
    @MainActor private static var rate: Double {
        let steady = 1 / RickMotion.Mark.motionFrameInterval
        return PerformanceMode.shared.lowPower ? steady : max(steady, displayRate)
    }
    private static var fadeSpan: TimeInterval { GlyphReveal.span + RickMotion.Mark.motionFrameInterval }

    init(streaming: Bool, text: String) {
        self.streaming = streaming
        self.text = text
        // Text this long is already on screen, so a view made for it shows it whole instead of sweeping it in.
        _box = State(initialValue: streaming ? RevealBox(instant: text.prefix(GlyphReveal.maxAnimated + 1).count > GlyphReveal.maxAnimated) : nil)
        _fadeEnd = State(initialValue: streaming ? Date(timeIntervalSinceNow: Self.fadeSpan) : .distantPast)
    }

    /// A settled reply is its plain content: no timeline and no text layout preference to collect, which is what a transcript of many replies would otherwise pay for on every pass.
    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if let box {
                let blur = reduceMotion || PerformanceMode.shared.hot ? 0 : RickMotion.wordFadeBlur
                TimelineView(FadeSchedule(rate: Self.rate, until: fadeEnd)) { context in
                    content.textRenderer(WordFadeRenderer(box: box, frame: Int(context.date.timeIntervalSinceReferenceDate * Self.rate), blur: blur))
                }
                .onPreferenceChange(Text.LayoutKey.self) { layouts in MainActor.assumeIsolated { measure(layouts) } }
            } else {
                content
            }
        }
        .onChange(of: text) { if box != nil { fadeEnd = Date(timeIntervalSinceNow: Self.fadeSpan) } }
        .onChange(of: streaming) { _, now in
            guard now, box == nil else { return }
            box = RevealBox()
            fadeEnd = Date(timeIntervalSinceNow: Self.fadeSpan)
        }
        .task(id: streaming) {
            guard !streaming, box != nil else { return }
            try? await Task.sleep(for: .seconds(Self.fadeSpan))
            if !Task.isCancelled { box = nil }
        }
    }

    /// Counts the glyphs laid out so far and where each text starts among them. O(texts) per layout pass.
    private func measure(_ layouts: [Text.LayoutKey.AnchoredLayout]) {
        guard let box, !layouts.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let texts = layouts.map { (key: TextKey($0.layout), lines: $0.layout.count) }
        let lines = texts.reduce(0) { $0 + $1.lines }
        box.state.withLock { state in
            state.reveal.grow(to: texts.reduce(0) { $0 + $1.key.count }, at: state.instant ? -.infinity : now) { _ in 0...max(0, lines - 1) }
            if state.reveal.total > 0 { state.instant = false }
            state.anchors = [:]
            state.lines = lines
            let settled = state.reveal.settled
            var base = RevealBox.Base()
            for text in texts {
                if state.anchors[text.key] == nil || base.glyph + text.key.count > settled { state.anchors[text.key] = base }
                state.tail = (text.key, base)
                base.glyph += text.key.count
                base.line += text.lines
            }
        }
    }
}
