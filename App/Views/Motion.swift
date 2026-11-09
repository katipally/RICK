import SwiftUI

enum RickMotion {
    // Tiers: five springs, measured from rest. Roles and names below pick one; call sites never build their own spring.
    /// No overshoot, 90% in about 90ms. A press arriving under the pointer, and the edge of a moving shape that leads.
    static var tight: Spring { Spring(duration: 0.14, bounce: 0) }
    /// About 3% overshoot. Snapping to a segment, tab or page, and the edge of a moving shape that trails.
    static var responsive: Spring { Spring(duration: 0.32, bounce: 0.25) }
    /// About 8% overshoot. Visible give: a release springing back through rest.
    static var elastic: Spring { Spring(duration: 0.42, bounce: 0.38) }
    /// About 15% overshoot. A resolved action landing, at most once per interaction.
    static var expressive: Spring { Spring(duration: 0.48, bounce: 0.48) }
    /// Unhurried. Opening large surfaces and ambient change.
    static var calm: Spring { Spring(duration: 0.5, bounce: 0.2) }
    private static var morphSpring: Spring { Spring(duration: 0.4, bounce: 0.2) }
    private static var valueSpring: Spring { Spring(duration: 0.35, bounce: 0) }

    // Names with call sites of their own, each pointed at a tier.
    /// Notch open, close and tab-driven resize. One curve so shape, header pill and tray agree.
    static let panel = Animation.spring(morphSpring)
    /// Opacity and color changes settle without overshoot.
    static let content = Animation.spring(valueSpring)
    /// Hover and small toggles.
    static let micro = Animation.spring(tight)
    /// A carousel or calendar scrolling to a page.
    static let page = Animation.spring(responsive)
    /// A flashcard turning over.
    static let flip = Animation.spring(morphSpring)
    /// One step of a countdown ring.
    static let tick = Animation.linear(duration: 1)
    /// Reduce Motion replaces a movement with a cross-fade of this length.
    static let reducedFade: TimeInterval = 0.15
    /// How far a pressed control shrinks.
    static let pressScale: CGFloat = 0.94
    /// A streamed word coming into focus, like the status label: how long it fades in, and the blur in points it starts from.
    static let wordFadeDuration: TimeInterval = 0.18
    static let wordFadeBlur: CGFloat = 6
    /// A tab body arriving through `rickSwap`: the blur in points and the slide in points it starts from.
    static let swapBlur: CGFloat = 6
    static let swapSlide: CGFloat = 16

    /// What just happened, not how it looks. Every role has a Reduce Motion substitute.
    enum Role {
        /// Touch-down: starts at once and never bounces under the pointer.
        case press
        /// The pointer lifts off a pressed control, which springs back through rest.
        case release
        /// Lands on a segment, tab or place.
        case snap
        /// A card changes size or form.
        case morph
        /// A number or value people read moves to its new value, and never overshoots it.
        case value
        /// Stage swap in: waits for the outgoing stage to clear.
        case reveal
        /// Stage swap out.
        case dismiss
        /// A resolved action lands.
        case success
        /// A bubble leaves its parent slowly enough for the liquid neck to read.
        case budOut
        /// A bubble returns without bounce, which would carry it through its parent.
        case budHome
    }

    static func animation(_ role: Role, reduceMotion: Bool) -> Animation {
        switch role {
        case .press: .spring(tight)
        case .release: reduceMotion ? still : .spring(elastic)
        case .snap: reduceMotion ? still : .spring(responsive)
        case .morph: reduceMotion ? still : .spring(morphSpring)
        case .value: reduceMotion ? still : .spring(valueSpring)
        case .reveal: (reduceMotion ? Animation.easeOut(duration: 0.2) : .spring(calm)).delay(0.14)
        case .dismiss: reduceMotion ? .easeIn(duration: 0.18) : .spring(duration: 0.3, bounce: 0.08)
        case .success: reduceMotion ? .easeOut(duration: 0.24) : .spring(expressive)
        case .budOut: reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.62, bounce: 0.22)
        case .budHome: reduceMotion ? .easeIn(duration: 0.18) : .spring(duration: 0.5, bounce: 0)
        }
    }

    /// One edge of a shape that stretches as it moves: the edge toward the target leads on the tight tier and the other trails on the
    /// responsive one, so the shape reaches across and then gathers in. Under Reduce Motion both edges share one spring and it slides.
    static func edge(leading: Bool, reduceMotion: Bool) -> Animation {
        reduceMotion ? still : .spring(leading ? tight : responsive)
    }

    /// Content replaced inside a container that stays put: the old blurs out as the new sharpens in. A fade under Reduce Motion.
    @MainActor static func swap(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.blurReplace)
    }

    /// Reduce Motion: a settle is a short spring with no overshoot.
    private static let still = Animation.spring(duration: 0.25, bounce: 0)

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
        /// How soft the content goes as it fades out and comes back.
        static let blur: CGFloat = 6
        /// The spring for the shape and every button budding or merging with it: it runs a touch past its new size and settles back.
        static let spring = Animation.spring(duration: morph, bounce: 0.18)
        /// A size change inside one state, like a new label widening the pill: longer and calmer than a change of state.
        static let resize = Animation.spring(duration: 0.4, bounce: 0.1)
        /// Stop coming and going under the pointer: the pill's width, the label's padding and the button, on one spring.
        static let hover = Animation.spring(duration: 0.3, bounce: 0.1)
        /// How long the pointer may be off the pill before Stop leaves, so overshooting its edge on the way to Stop does not undo it.
        static let hoverHold = Duration.milliseconds(120)
        /// A width change this soon after the pointer moved is the pointer's own, so the pill follows it at once instead of waiting out `settle`.
        static let hoverFollow = Duration.milliseconds(100)
        /// The spring as it starts when a change begins at t=0 and nothing has waited yet.
        static let shape = spring.delay(fadeOut)
        /// Fade in, as it starts at t=0, for the last `fadeIn` of the clock.
        static let reveal = fadeInAnimation.delay(total - fadeIn)
        /// Reduce Motion: the shape snaps and content cross-fades.
        static let reduced = Animation.easeInOut(duration: RickMotion.reducedFade)
    }

    /// A working label: its brightness breathes, and a changed label blurs out then in word by word.
    enum StatusLabel {
        /// One full breath, between these opacities, and the opacity it holds at when stopped.
        static let breathPeriod: TimeInterval = 1.8
        static let breathLow = 0.75
        static let breathHigh = 0.95
        static let rest = 0.9
        /// The white glow that breathes with the text.
        static let glowOpacity = 0.25
        static let glowRadius: CGFloat = 5
        /// The old label's blur-out, which the new words wait for.
        static let outDuration: TimeInterval = 0.05
        /// A word's blur-in, and the gap between one word starting and the next.
        static let wordBlur: CGFloat = 6
        static let wordDuration: TimeInterval = 0.15
        static let wordStagger: TimeInterval = 0.1
        /// The whole swap, so the stagger tightens for long labels to fit it.
        static let maxTotal: TimeInterval = 0.6
    }

    /// Rick's mark: audio levels ease toward their targets with these time constants, so a bar jumps up with a syllable and falls back slower.
    enum Mark {
        static let attackSeconds = 0.025
        static let releaseSeconds = 0.26
        /// Seconds for the dots to morph from one state's shape into the next.
        static let morph = 0.65
        /// Seconds for one idle breath, one working pulse lap around the ring, and one speaking wave.
        static let breathPeriod = 4.0
        static let chasePeriod = 1.15
        static let speakPeriod = 1.4
        /// Working's dots at rest and at the crest of the swell, in design units, how much wider the crest is drawn along the ring,
        /// and the exponent that narrows the swell to about two dots wide.
        static let chaseDot = 4.5
        static let chaseSwell = 8.5
        static let chaseStretch = 0.14
        static let chaseSharpness = 0.83
        /// Working's ring turns clockwise this many radians a second, plus as many again as `spinUp` on entering working, easing away over about `spinUpSeconds`.
        static let spin = Double.pi / 6
        static let spinUp = Double.pi / 2
        static let spinUpSeconds = 0.35
        /// Working's bloom out of its seed dot: the seconds the dots take to open from it, the seconds the ring takes to settle,
        /// its size against the resting ring at the start and at its widest, and the share of the bloom spent growing to that widest.
        static let bloomOpen = 0.18
        static let bloom = 0.45
        static let bloomFrom = 0.77
        static let bloomPeak = 1.15
        static let bloomCrest = 0.55
        /// How far a listening bar reaches above and below a dot's own height at rest, in dot radii.
        static let barRest = 0.35
        /// A listening bar's height at full scale, in the mark's design units out of 80.
        static let barPeakHeight = 76.0
        /// The widest gap between listening bars' centers, and the room kept from the view's edge to the outer bars' centers, in design units.
        static let barPitch = 19.0
        static let barMargin = 14.0
        /// A bar's width as a share of the pitch, and how narrow its dot is drawn against its height.
        static let barWidthShare = 0.6
        static let barSqueeze = 0.7
        /// How much of the middle bar's height the outermost bar loses (the row falls off linearly between), the share of a bar's height its own bands can take away,
        /// and the seconds each step outward adds to a bar's attack and release, so the voice reads as a ripple leaving the middle.
        static let barFalloff: Float = 0.6
        static let barVariation: Float = 0.3
        static let rippleLagSeconds = 0.03
        /// The quiet ripple: how far it lifts a bar, in dot radii, and its period in seconds.
        static let rippleReach = 0.6
        static let ripplePeriod = 1.8
        /// Listening halos: lit a little at rest and more as the bar rises.
        static let listeningGlow = 0.7
        static let listeningGlowLevel = 0.9
        /// Working halos, lit at rest and more as the pulse passes.
        static let workingGlow = 0.6
        static let workingGlowPulse = 1.6
        /// Exponent on a band's level before it sets a bar's height. A little below 1 keeps quiet speech visible without lifting ordinary speech to the top.
        static let audioCurve = 0.85
        static let breathGrowth = 0.05
        /// The dimmest a dot gets while another leads.
        static let dimmest = 0.35
        /// Seconds between frames. A breath moves too slowly to show more than 15 a second and a check more than 30; a voice shapes each bar and working's swell sweeps the ring, which need 60.
        static let idleFrameInterval = 1.0 / 15
        static let calmFrameInterval = 1.0 / 30
        static let voiceFrameInterval = 1.0 / 60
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
