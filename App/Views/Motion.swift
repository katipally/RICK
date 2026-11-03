import SwiftUI

enum RickMotion {
    /// Notch open, close and tab-driven resize. One curve so shape, header pill and tray agree.
    static let panel = Animation.smooth(duration: 0.36)
    /// Opacity changes should settle without the velocity of a resize spring.
    static let content = Animation.easeInOut(duration: 0.22)
    /// Hover and small toggles.
    static let micro = Animation.snappy(duration: 0.16)
    /// A carousel or calendar scrolling to a page.
    static let page = Animation.smooth
    /// A flashcard turning over.
    static let flip = Animation.smooth(duration: 0.45)
    /// One step of a countdown ring.
    static let tick = Animation.linear(duration: 1)
    /// Reduce Motion replaces a movement with a cross-fade of this length.
    static let reducedFade: TimeInterval = 0.15
    /// How far a pressed control shrinks.
    static let pressScale: CGFloat = 0.94
    /// A streamed word fading in: same length as `content`, and how far it settles upward in points.
    static let wordFadeDuration: TimeInterval = 0.22
    static let wordFadeRise: CGFloat = 2
    /// How long a moving pill's trailing edge waits for its leading edge, so the pill stretches in transit.
    static let edgeLag: TimeInterval = 0.06

    /// What just happened, not how it looks. Every role has a Reduce Motion substitute.
    enum Role {
        /// Touch-down, release and snap-to-place: a micro scale.
        case press, release, snap
        /// A card changes size or form.
        case morph
        /// Stage swap in: waits for the outgoing stage to clear.
        case reveal
        /// Stage swap out.
        case dismiss
        /// A bubble leaves its parent slowly enough for the liquid neck to read.
        case budOut
        /// A bubble returns without bounce, which would carry it through its parent.
        case budHome
    }

    static func animation(_ role: Role, reduceMotion: Bool) -> Animation {
        switch role {
        case .press, .release, .snap: reduceMotion ? reduced : micro
        case .morph: reduceMotion ? reduced : .spring(duration: 0.4, bounce: 0.2)
        case .reveal: (reduceMotion ? reduced : .spring(duration: 0.5, bounce: 0.2)).delay(0.14)
        case .dismiss: reduceMotion ? reduced : .spring(duration: 0.3, bounce: 0.08)
        case .budOut: reduceMotion ? reduced : .spring(duration: 0.62, bounce: 0.22)
        case .budHome: reduceMotion ? reduced : .spring(duration: 0.5, bounce: 0)
        }
    }

    private static let reduced = Animation.easeOut(duration: 0.2)

    /// The one clock for every pill state change and the attach sheet, from the change at t=0: content fades out for `fadeOut`,
    /// then shape and buttons morph together for `morph`, and content fades back in during the last `fadeIn` of that, so all of it lands at `total`.
    enum Pill {
        static let fadeOut: TimeInterval = 0.09
        static let morph: TimeInterval = 0.25
        static let fadeIn: TimeInterval = 0.12
        static let total = fadeOut + morph
        /// A width change inside one state, like a new tool label, waits this long for the next one before it moves the pill.
        static let settle = Duration.milliseconds(120)

        static let fadeOutAnimation = Animation.easeOut(duration: fadeOut)
        static let fadeInAnimation = Animation.easeOut(duration: fadeIn)
        /// Soft spring for the shape and every button budding or merging with it.
        static let spring = Animation.spring(duration: morph, bounce: 0.12)
        /// The spring as it starts when a change begins at t=0 and nothing has waited yet.
        static let shape = spring.delay(fadeOut)
        /// Fade in, as it starts at t=0, for the last `fadeIn` of the clock.
        static let reveal = fadeInAnimation.delay(total - fadeIn)
        /// Reduce Motion: the shape snaps and content cross-fades.
        static let reduced = Animation.easeInOut(duration: RickMotion.reducedFade)
    }

    /// The sweep across working text: one clock for every instance so they stay in phase, drawn at a modest frame rate.
    enum Shimmer {
        static let period: TimeInterval = 1.6
        static let frameInterval: TimeInterval = 1.0 / 30
        /// The band's width as a share of the text, with a floor for short text.
        static let bandShare: CGFloat = 0.5
        static let bandMin: CGFloat = 44
        /// How far the dark band dips the text, faint enough to keep 4.5:1 against the pill over a white backdrop.
        static let dip = 0.14
    }

    /// The voice waveform's bars rise and fall by these shares of the distance to their target per 60 Hz frame.
    enum Waveform {
        static let attack: Float = 0.7
        static let release: Float = 0.2
        static func frameInterval(reduceMotion: Bool) -> TimeInterval { 1.0 / (reduceMotion ? 30 : 60) }
    }

    /// Rick's mark: dots ease toward their targets by these shares of the distance per 60 Hz frame, like the waveform bars.
    enum Mark {
        static let attack = 0.7
        static let release = 0.2
        /// Seconds for one idle breath, one chase lap around the ring, and one speaking pulse.
        static let breathPeriod = 4.0
        static let chasePeriod = 1.1
        static let speakPeriod = 0.65
        /// How long the success or failure tint takes to fade out.
        static let flash = 0.9
        /// Largest growth of a dot over its resting size: audio at full scale (the most the top dot can swell before it leaves the square), breathing, and the done or error swell.
        static let audioGrowth = 0.4
        static let breathGrowth = 0.05
        static let flashGrowth = 0.2
        /// Chase tail length in dots, and the dimmest a dot gets while another leads.
        static let chaseTail = 1.1
        static let dimmest = 0.35
    }

    /// The pill's drop out of a closed notch runs on a linear clock; `DropCurve` carries the weight. The close is the same poses backwards, quicker.
    enum Dictation {
        static let fade = RickMotion.reducedFade
        /// One frame at 60 Hz.
        static let mountFrame = Duration.milliseconds(16)

        static let drop: TimeInterval = 0.5
        static let retract: TimeInterval = 0.4
    }
}

/// How far the pill has travelled (0 tucked, 1 at rest) at `progress` of the drop, a cubic Hermite spline through (progress, travel, slope)
/// knots. It is slow to leave the notch (40% of the clock covers 12% of the way), accelerates through the snap, overshoots a little and settles.
nonisolated enum DropCurve {
    private static let knots: [(u: Double, share: Double, slope: Double)] = [(0, 0, 0), (0.3, 0.1, 0.5), (0.5, 0.65, 2.4), (0.72, 0.86, 1), (0.8, 1, 2.2), (0.86, 1.045, 0), (1, 1, 0)]

    static func travel(_ progress: Double) -> Double {
        let u = min(max(progress, 0), 1)
        guard let i = knots.indices.dropLast().last(where: { knots[$0].u <= u }) else { return 0 }
        let (a, b) = (knots[i], knots[i + 1])
        let width = b.u - a.u, s = (u - a.u) / width
        return (2 * s * s * s - 3 * s * s + 1) * a.share + (s * s * s - 2 * s * s + s) * width * a.slope
            + (-2 * s * s * s + 3 * s * s) * b.share + (s * s * s - s * s) * width * b.slope
    }
}

extension View {
    func rickAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(RickAnimation(animation: animation, reduced: .easeInOut(duration: RickMotion.reducedFade), value: value))
    }

    func rickAnimation<V: Equatable>(_ role: RickMotion.Role, value: V) -> some View {
        modifier(RickAnimation(animation: RickMotion.animation(role, reduceMotion: false),
                               reduced: RickMotion.animation(role, reduceMotion: true), value: value))
    }
}

private struct RickAnimation<V: Equatable>: ViewModifier {
    let animation: Animation
    let reduced: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? reduced : animation, value: value)
    }
}

extension View {
    /// Shrinks while pressed and settles back on release. Under Reduce Motion it dims instead.
    func rickPress(_ isPressed: Bool) -> some View { modifier(RickPress(isPressed: isPressed)) }
}

private struct RickPress: ViewModifier {
    let isPressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? RickMotion.pressScale : 1)
            .opacity(isPressed && reduceMotion ? RickOpacity.pressed : 1)
            .rickAnimation(isPressed ? RickMotion.Role.press : .release, value: isPressed)
    }
}
