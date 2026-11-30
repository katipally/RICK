import RCore
import Synchronization
import SwiftUI

public enum RickMarkState: Equatable, Sendable {
    case idle
    /// One level (0...1) per band. Any count becomes a row of the dot count that peaks at the middle dot or pair of dots.
    case listening(bands: [Float])
    case working
    /// An approval or a question waits: the ring holds still with brighter halos.
    case needsYou
    case speaking(level: Float)
    case complete
    case error

    public enum Kind: Sendable {
        case idle, listening, working, needsYou, speaking, complete, error

        /// Shapes that hold still once drawn, so the mark stops its clock after they settle. Idle also rests, after its breaths.
        var rests: Bool { self == .needsYou || self == .complete || self == .error }
    }

    public var kind: Kind {
        switch self {
        case .idle: .idle
        case .listening: .listening
        case .working: .working
        case .needsYou: .needsYou
        case .speaking: .speaking
        case .complete: .complete
        case .error: .error
        }
    }

    /// Nil lights the halos in the mark's own color.
    fileprivate var glow: Color? {
        switch self {
        case .complete: .rickSuccess
        case .error: .rickError
        case .working: nil
        default: .rickAccent
        }
    }

    /// How many dots from the middle (the two middle dots of an even count share distance 0).
    public static func distance(of dot: Int, dots: Int) -> Int { abs(2 * dot - (dots - 1)) / 2 }

    /// One value per dot, tallest in the middle and falling off toward the edges whatever the voice's pitch: the overall loudness (the RMS of the bands) sets the middle,
    /// each step outward keeps less of it, and a distance's own bands (low to high, one slice per distance, lowest at the middle) can pull it down a little further.
    /// No dot ever exceeds the one nearer the middle, and silence is flat. O(bands + dots).
    public static func centerOut(_ bands: [Float], dots: Int) -> [Float] {
        let groups = (dots + 1) / 2
        let levels = bands.map { min(max($0, 0), 1) }
        let loudness = (levels.reduce(0) { $0 + $1 * $1 } / Float(max(levels.count, 1))).squareRoot()
        let loudest = levels.max() ?? 0
        var cap = loudness
        let ring = (0 ..< groups).map { group -> Float in
            let lower = group * levels.count / groups, upper = max(lower + 1, (group + 1) * levels.count / groups)
            let mean = lower < levels.count ? levels[lower ..< min(upper, levels.count)].reduce(0, +) / Float(min(upper, levels.count) - lower) : 0
            let falloff = 1 - RickMotion.Mark.barFalloff * Float(group) / Float(max(groups - 1, 1))
            let share = group == 0 || loudest == 0 ? 1 : 1 - RickMotion.Mark.barVariation + RickMotion.Mark.barVariation * mean / loudest
            cap = min(cap, loudness * falloff * share)
            return cap
        }
        return (0 ..< dots).map { ring[distance(of: $0, dots: dots)] }
    }
}

/// Rick's mark, the one drawing both platforms use: six dots that gather into a shape for each state, sized from whatever square the view is given.
/// Idle breathes on a ring, listening stands the dots in a row of capsules that rise and fall with each band like an equalizer, working blooms out of one dot and sends a swell clockwise around a slowly turning ring,
/// needsYou holds the ring still, speaking waves the row with the voice, complete draws a check and error a cross. A change of state morphs between the shapes.
/// Under Reduce Motion (or `still`) nothing travels, breathes or morphs: audio still sets dot size (unsmoothed) and working fades the whole ring in and out.
///
/// Its clock runs only while a state moves and `paused` is false, and stops once a resting state, or idle after its breaths, has settled. The caller decides `paused` (off screen, scene inactive).
public struct RickMarkDrawing: View {
    private let state: () -> RickMarkState
    private let kind: RickMarkState.Kind?
    private let color: Color
    /// Width over height of the view. Listening spreads its row across the extra width.
    private let aspect: CGFloat
    private let paused: Bool
    private let still: Bool
    private let frameInterval: TimeInterval
    /// How long idle breathes after it begins, or 0 to hold its resting ring.
    private let idleBreathing: TimeInterval
    private let rendersAsynchronously: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pose = RickMarkPose()
    @State private var settled = false

    /// The part of the design square the canvas shows: the ring and every shape, with room for the glow.
    fileprivate nonisolated static let span = 80.0
    fileprivate static let glowStrength = 1.5
    /// Blur radius in design units and the opacity each halo adds at full glow: a broad faint one under a small bright one.
    fileprivate static let halos: [(blur: CGFloat, opacity: Double)] = [(6, 0.15), (2.3, 0.35)]
    private nonisolated static let outlines = MarkGeometry.dots.map { Path(MarkGeometry.outline(variant: $0.variant)) }
    /// The halos redraw every this many frames: a blurred layer is the mark's costliest pass, and a glow that trails the dots by a frame is not seen.
    private static let haloEvery = 2.0
    /// Capsule outlines by dot and reach in steps of 1/`reachSteps` of a radius, so a moving bar looks its paths up instead of building them every frame. Bounded by the reach a bar can have.
    private nonisolated static let reachSteps = 20.0
    private nonisolated static let capsules = Mutex<[CapsuleKey: Path]>([:])
    private struct CapsuleKey: Hashable { let variant: Int; let step: Int }

    /// Each dot's outline, in the design square. O(dots).
    fileprivate nonisolated static func placed(_ dots: [MarkDot]) -> [Path] {
        dots.indices.map { index in
            let reach = dots[index].reach
            let outline: Path
            if reach == 0 {
                outline = outlines[index]
            } else {
                let key = CapsuleKey(variant: index, step: Int((reach * reachSteps).rounded()))
                outline = capsules.withLock { cache in
                    if let path = cache[key] { return path }
                    let path = Path(MarkGeometry.outline(variant: index, reach: Double(key.step) / reachSteps))
                    cache[key] = path
                    return path
                }
            }
            return outline.applying(dots[index].placement)
        }
    }

    fileprivate nonisolated static func fit(_ canvas: inout GraphicsContext, _ size: CGSize) {
        let unit = min(size.width, size.height) / span
        canvas.translateBy(x: size.width / 2, y: size.height / 2)
        canvas.scaleBy(x: unit, y: unit)
        canvas.translateBy(x: -MarkGeometry.side / 2, y: -MarkGeometry.side / 2)
    }

    /// A state that changes now and then. `frameInterval` is the clock's pace while it moves; a still mark uses `RickMotion.Mark.calmFrameInterval`.
    public init(state: RickMarkState = .idle, color: Color = .rickTextPrimary, paused: Bool = false, still: Bool = false, frameInterval: TimeInterval, idleBreathing: TimeInterval = 0, rendersAsynchronously: Bool = false) {
        self.state = { state }
        kind = state.kind
        aspect = 1
        (self.color, self.paused, self.still, self.frameInterval, self.idleBreathing, self.rendersAsynchronously) = (color, paused, still, frameInterval, idleBreathing, rendersAsynchronously)
    }

    /// A state that changes every frame, like the voice's bands: `state` is read from the mark's own timeline, so the views around it never redraw for it.
    public init(live state: @escaping () -> RickMarkState, color: Color = .rickTextPrimary, aspect: CGFloat = 1, paused: Bool = false, still: Bool = false, frameInterval: TimeInterval = RickMotion.Mark.voiceFrameInterval, rendersAsynchronously: Bool = false) {
        self.state = state
        kind = nil
        (self.color, self.aspect, self.paused, self.still, self.rendersAsynchronously, self.frameInterval) = (color, aspect, paused, still, rendersAsynchronously, frameInterval)
        idleBreathing = 0
    }

    private var motionless: Bool { reduceMotion || still }
    private var rests: Bool { kind.map { $0.rests || $0 == .idle } ?? false }

    /// Seconds after a change of state until a resting shape has stopped moving, or nil for a state that keeps moving.
    private var settleAfter: TimeInterval? {
        guard let kind, rests else { return nil }
        return kind == .idle ? max(idleBreathing, RickMotion.Mark.morph) : RickMotion.Mark.morph
    }

    public var body: some View {
        let base = color
        let interval = motionless ? RickMotion.Mark.calmFrameInterval : frameInterval
        TimelineView(.animation(minimumInterval: interval, paused: paused || rests && (settled || motionless))) { context in
            let current = state()
            let dots = pose.advance(to: context.date.timeIntervalSinceReferenceDate, state: current, still: motionless, aspect: Double(aspect), idleBreathing: idleBreathing)
            let tint = current.glow ?? base
            ZStack {
                MarkHalo(dots: dots, tint: tint, generation: Int(context.date.timeIntervalSinceReferenceDate / (interval * Self.haloEvery)), rendersAsynchronously: rendersAsynchronously).equatable()
                Canvas(rendersAsynchronously: rendersAsynchronously) { canvas, size in
                    Self.fit(&canvas, size)
                    for (path, dot) in zip(Self.placed(dots), dots) { canvas.fill(path, with: .color(base.opacity(dot.opacity))) }
                }
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .task(id: kind) {
            settled = false
            guard let rest = settleAfter else { return }
            try? await Task.sleep(for: .seconds(rest + RickMotion.Mark.restMargin))
            settled = true
        }
    }
}

/// The glow under the dots. Equatable on its generation, so SwiftUI keeps the last drawn halo for the frames in between instead of blurring it again.
private struct MarkHalo: View, Equatable {
    let dots: [MarkDot]
    let tint: Color
    let generation: Int
    let rendersAsynchronously: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.generation == rhs.generation && lhs.tint == rhs.tint }

    var body: some View {
        Canvas(rendersAsynchronously: rendersAsynchronously) { canvas, size in
            RickMarkDrawing.fit(&canvas, size)
            let paths = RickMarkDrawing.placed(dots)
            for halo in RickMarkDrawing.halos {
                canvas.drawLayer { layer in
                    layer.addFilter(.blur(radius: halo.blur))
                    for (path, dot) in zip(paths, dots) {
                        layer.fill(path, with: .color(tint.opacity(min(1, RickMarkDrawing.glowStrength * halo.opacity * dot.glow) * dot.opacity)))
                    }
                }
            }
        }
    }
}

/// One dot of a shape, in the design square. `sx`, `sy` and `sxy` are the symmetric matrix that stretches its outline, in any direction, and `reach` pulls it into a capsule, in radii.
/// A matrix rather than an angle, so a blend between shapes never spins a dot.
fileprivate struct MarkDot {
    var x: Double, y: Double, radius: Double
    var sx = 1.0, sy = 1.0, sxy = 0.0, reach = 0.0, opacity = 1.0
    /// How strongly its halos light, 1 for the common glow.
    var glow = 1.0

    var placement: CGAffineTransform { CGAffineTransform(a: radius * sx, b: radius * sxy, c: radius * sxy, d: radius * sy, tx: x, ty: y) }

    func blended(to other: Self, by amount: Double) -> Self {
        func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * amount }
        return Self(x: mix(x, other.x), y: mix(y, other.y), radius: mix(radius, other.radius), sx: mix(sx, other.sx), sy: mix(sy, other.sy),
                    sxy: mix(sxy, other.sxy), reach: mix(reach, other.reach), opacity: mix(opacity, other.opacity), glow: mix(glow, other.glow))
    }
}

/// No speed at either end.
private func smoothstep(_ progress: Double) -> Double {
    let clamped = min(max(progress, 0), 1)
    return clamped * clamped * (3 - 2 * clamped)
}

/// The dots each frame: the state's shape at that moment, blended from wherever the dots were when the state changed so a change never jumps.
/// Advanced from the mark's timeline, so nothing runs while it is paused. O(dots) per frame.
private final class RickMarkPose {
    private static let count = MarkGeometry.dots.count
    private static let check: [(Double, Double)] = [(18, 49), (29, 61), (40, 72), (51, 59), (64, 45), (77, 31)]
    private static let cross: [(Double, Double)] = [(35, 35), (48, 48), (65, 65), (65, 35), (35, 65), (52, 52)]
    /// Where working blooms from: every dot gathered into one small dot at the top of the ring.
    private static let seed = [MarkDot](repeating: MarkDot(x: 50, y: 50 - RickMotion.Mark.bloomFrom * MarkGeometry.ringRadius, radius: RickMotion.Mark.chaseDot), count: count)

    private var kind: RickMarkState.Kind?
    private var departed = [MarkDot]()
    private var shown = [MarkDot]()
    private var changed = -Double.infinity
    private var clock: Double?
    private var levels = [Double](repeating: 0, count: RickMarkPose.count)

    func advance(to now: Double, state: RickMarkState, still: Bool, aspect: Double, idleBreathing: TimeInterval) -> [MarkDot] {
        let elapsed = min(now - (clock ?? now), 0.1)
        clock = now

        if kind != state.kind {
            // Working blooms from its seed even when the mark first appears in it, since a new mark goes up as a turn starts working.
            if state.kind == .working { departed = Self.seed } else if kind != nil { departed = shown }
            changed = now
        }
        kind = state.kind

        let aim = Self.audio(for: state)
        let lag = state.kind == .listening ? RickMotion.Mark.rippleLagSeconds : 0
        for dot in 0 ..< Self.count {
            let seconds = (aim[dot] > levels[dot] ? RickMotion.Mark.attackSeconds : RickMotion.Mark.releaseSeconds) + lag * Double(RickMarkState.distance(of: dot, dots: Self.count))
            levels[dot] += (aim[dot] - levels[dot]) * (still ? 1 : 1 - exp(-elapsed / seconds))
        }

        let target = Self.dots(for: state, levels: levels, at: now, since: now - changed, still: still || state.kind.rests, aspect: aspect, idleBreathing: idleBreathing)
        let eased = still ? 1 : smoothstep((now - changed) / (state.kind == .working ? RickMotion.Mark.bloomOpen : RickMotion.Mark.morph))
        shown = departed.count == target.count && eased < 1 ? zip(departed, target).map { $0.blended(to: $1, by: eased) } : target
        return shown
    }

    /// The level each dot is driven by: nothing but listening and speaking carry any.
    private static func audio(for state: RickMarkState) -> [Double] {
        switch state {
        case .listening(let bands): RickMarkState.centerOut(bands, dots: count).map(Double.init)
        case .speaking(let level): [Double](repeating: Double(min(max(level, 0), 1)), count: count)
        default: silence
        }
    }

    private static let silence = [Double](repeating: 0, count: count)

    /// `since` is the seconds since the state began, which only working's bloom and spin-up and idle's breaths read.
    private static func dots(for state: RickMarkState, levels: [Double], at time: Double, since: Double, still: Bool, aspect: Double, idleBreathing: TimeInterval) -> [MarkDot] {
        let wave = 2 * Double.pi * time / RickMotion.Mark.speakPeriod
        // The ring's steady clockwise turn, plus a spin that starts fast on entering working and eases away: the integral of the burst's decaying speed.
        let ease = RickMotion.Mark.spinUpSeconds
        let turn = RickMotion.Mark.spin * time + RickMotion.Mark.spinUp * ease * (1 - exp(-since / ease))
        let bloom = since / RickMotion.Mark.bloom, crest = RickMotion.Mark.bloomCrest
        let opening = RickMotion.Mark.bloomFrom + (RickMotion.Mark.bloomPeak - RickMotion.Mark.bloomFrom) * smoothstep(bloom / crest)
            - (RickMotion.Mark.bloomPeak - 1) * smoothstep((bloom - crest) / (1 - crest))
        return (0 ..< count).map { index in
            let i = Double(index)
            var angle = -Double.pi / 2 + i * Double.pi / 3
            var ring = MarkGeometry.ringRadius, radius = MarkGeometry.dotRadius
            var x = 0.0, y = 0.0, sx = 1.0, sy = 1.0, sxy = 0.0, reach = 0.0, opacity = 1.0, glow = 1.0
            var onRing = true
            switch state {
            case .idle:
                if !still, since < idleBreathing {
                    let breath = sin(2 * Double.pi * since / RickMotion.Mark.breathPeriod)
                    ring += 1.05 * breath
                    radius *= 1 + RickMotion.Mark.breathGrowth * breath
                }
            case .needsYou:
                glow = RickMotion.Mark.workingGlow + RickMotion.Mark.workingGlowPulse / 2
            case .working:
                if still {
                    opacity = RickMotion.Mark.dimmest + (1 - RickMotion.Mark.dimmest) * (0.5 + 0.5 * sin(2 * Double.pi * time / RickMotion.Mark.chasePeriod))
                } else {
                    angle += turn
                    // Dots run clockwise on screen (y is down), so the swell reaches dot i + 1 a sixth of a lap after dot i.
                    // A power of a raised cosine: a bell about as wide as a Gaussian of sigma 0.35 laps, that falls to zero opposite its crest and wraps without a seam.
                    let pulse = pow(0.5 + 0.5 * cos(2 * Double.pi * (time / RickMotion.Mark.chasePeriod - i / 6)), RickMotion.Mark.chaseSharpness)
                    ring = ring * opening + 1.1 * pulse
                    radius = RickMotion.Mark.chaseDot + (RickMotion.Mark.chaseSwell - RickMotion.Mark.chaseDot) * pulse
                    // Stretched along the ring and pinched across it, by the same factor so the swell keeps its area.
                    let along = 1 + RickMotion.Mark.chaseStretch * pulse, across = 1 / along
                    let (c, s) = (cos(angle), sin(angle))
                    (sx, sy, sxy) = (along * s * s + across * c * c, along * c * c + across * s * s, (across - along) * s * c)
                    glow = RickMotion.Mark.workingGlow + RickMotion.Mark.workingGlowPulse * pulse
                }
                if still { glow = RickMotion.Mark.workingGlow + RickMotion.Mark.workingGlowPulse / 2 }
            case .listening:
                onRing = false
                // The row spreads across the width the view has, to a widest pitch; each bar is a share of its pitch, and its peak fills the same height whatever its size.
                let pitch = min(RickMotion.Mark.barPitch, (RickMarkDrawing.span * aspect - 2 * RickMotion.Mark.barMargin) / Double(count - 1))
                let level = levels[index]
                radius = RickMotion.Mark.barWidthShare * pitch / (2 * RickMotion.Mark.barSqueeze)
                (x, y) = (50 + (i - Double(count - 1) / 2) * pitch, 50)
                sx = RickMotion.Mark.barSqueeze
                // Quiet bars breathe in a ripple travelling out from the middle that gives way to the voice as it rises, so the row is never dead.
                let ripple = still ? 0 : RickMotion.Mark.rippleReach * (0.5 + 0.5 * sin(2 * Double.pi * time / RickMotion.Mark.ripplePeriod - abs(i - Double(count - 1) / 2) * 0.9)) * max(0, 1 - 3 * level)
                let peak = RickMotion.Mark.barPeakHeight / (2 * radius) - 1
                reach = RickMotion.Mark.barRest + ripple + (peak - RickMotion.Mark.barRest) * pow(level, RickMotion.Mark.audioCurve)
                glow = RickMotion.Mark.listeningGlow + RickMotion.Mark.listeningGlowLevel * level
            case .speaking:
                onRing = false
                (x, y) = (20 + i * 12, 50)
                let drive = 0.3 + 0.7 * levels[index]
                if still {
                    radius *= 1 + 0.4 * levels[index]
                } else {
                    y += drive * (6 * sin(wave + i * 0.88) + 2 * sin(wave / 2 - i * 0.6))
                    radius += 0.65 * drive * sin(0.85 * wave + i * 0.9)
                }
            case .complete:
                onRing = false
                (x, y) = check[index]
                if !still { radius *= 1 + 0.035 * sin(time * 2 - i * 0.3) }
            case .error:
                onRing = false
                (x, y) = cross[index]
                radius = index == 1 || index == 5 ? 10.2 : 9.2
                if !still { radius *= 1 + 0.045 * sin(time * 2) }
            }
            if onRing { (x, y) = (50 + ring * cos(angle), 50 + ring * sin(angle)) }
            return MarkDot(x: x, y: y, radius: radius, sx: sx, sy: sy, sxy: sxy, reach: reach, opacity: opacity, glow: glow)
        }
    }
}
