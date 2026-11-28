import RCore
import RDesign
import SwiftUI

enum RickMarkState: Equatable, Sendable {
    case idle
    case working
    /// An approval or a question waits: the ring holds still with brighter halos.
    case needsYou
    case complete
    case error

    fileprivate enum Kind {
        case idle, working, needsYou, complete, error

        /// Shapes that hold still once drawn, so the mark stops its clock after they settle. Idle also rests, after its breaths, or at once when motion is off.
        var rests: Bool { self == .needsYou || self == .complete || self == .error }
    }

    fileprivate var kind: Kind {
        switch self {
        case .idle: .idle
        case .working: .working
        case .needsYou: .needsYou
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
}

/// Rick's mark: six dots that gather into a shape for each state, drawn in a square of `size` points that grows with text size.
/// Idle breathes on a ring for two breaths and then rests, working blooms out of one dot and sends a swell clockwise around a slowly turning ring,
/// needsYou holds the ring still, complete draws a check and error a cross.
/// A change of state morphs between the shapes. The mark is decorative: the view around it speaks the state.
///
/// Its clock runs only while a state moves and the scene is active, and stops once a resting state, or idle after its breaths, has settled. Under Reduce Motion or Low Power Mode nothing travels,
/// breathes or morphs: working fades the whole ring in and out. A mark off screen is not alive, so it costs nothing.
/// Reverting complete or error to idle after a beat is the caller's to do.
struct RickMarkView: View {
    private let state: RickMarkState
    private let color: Color
    @ScaledMetric private var side: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var pose = RickMarkPose()
    @State private var settled = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// The part of the design square the canvas shows: the ring and every shape, with room for the glow.
    fileprivate nonisolated static let span = 80.0
    private static let glowStrength = 1.5
    /// Blur radius in design units and the opacity each halo adds at full glow: a broad faint one under a small bright one.
    private static let halos: [(blur: CGFloat, opacity: Double)] = [(6, 0.15), (2.3, 0.35)]
    private static let outlines = MarkGeometry.dots.map { Path(MarkGeometry.outline(variant: $0.variant)) }

    init(state: RickMarkState = .idle, size: CGFloat, color: Color = .rickTextPrimary) {
        self.state = state
        self.color = color
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let kind = state.kind, still = reduceMotion || lowPower
        let interval = still ? RickMotion.Mark.calmFrameInterval : RickMotion.Mark.motionFrameInterval
        TimelineView(.animation(minimumInterval: interval, paused: scenePhase != .active || (kind.rests || kind == .idle) && (settled || still))) { context in
            let dots = pose.advance(to: context.date.timeIntervalSinceReferenceDate, state: state, still: still)
            let base = color, tint = state.glow ?? base
            Canvas(rendersAsynchronously: true) { canvas, size in
                let unit = min(size.width, size.height) / Self.span
                canvas.translateBy(x: size.width / 2, y: size.height / 2)
                canvas.scaleBy(x: unit, y: unit)
                canvas.translateBy(x: -MarkGeometry.side / 2, y: -MarkGeometry.side / 2)
                let paths = dots.indices.map { index in
                    (dots[index].reach == 0 ? Self.outlines[index] : Path(MarkGeometry.outline(variant: index, reach: dots[index].reach))).applying(dots[index].placement)
                }
                for halo in Self.halos {
                    canvas.drawLayer { layer in
                        layer.addFilter(.blur(radius: halo.blur))
                        for (path, dot) in zip(paths, dots) {
                            layer.fill(path, with: .color(tint.opacity(min(1, Self.glowStrength * halo.opacity * dot.glow) * dot.opacity)))
                        }
                    }
                }
                for (path, dot) in zip(paths, dots) { canvas.fill(path, with: .color(base.opacity(dot.opacity))) }
            }
        }
        .frame(width: side, height: side)
        .task(id: kind) {
            settled = false
            guard let rest = kind == .idle ? idleBreathing : kind.rests ? RickMotion.Mark.morph : nil else { return }
            try? await Task.sleep(for: .seconds(rest + RickMotion.Mark.restMargin))
            settled = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .accessibilityHidden(true)
    }
}

/// One dot of a shape, in the design square. `sx`, `sy` and `sxy` are the symmetric matrix that stretches its outline, in any direction, and `reach` pulls it into a capsule, in radii.
/// A matrix rather than an angle, so a blend between shapes never spins a dot.
private struct MarkDot {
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

/// How long idle breathes after it begins: whole cycles, so it ends at its rest pose.
private let idleBreathing = 2 * RickMotion.Mark.breathPeriod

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

    func advance(to now: Double, state: RickMarkState, still: Bool) -> [MarkDot] {
        if kind != state.kind {
            // Working blooms from its seed even when the mark first appears in it, since a new mark goes up as a turn starts working.
            if state.kind == .working { departed = Self.seed } else if kind != nil { departed = shown }
            changed = now
        }
        kind = state.kind

        let target = Self.dots(for: state, at: now, since: now - changed, still: still || state.kind.rests)
        let eased = still ? 1 : smoothstep((now - changed) / (state.kind == .working ? RickMotion.Mark.bloomOpen : RickMotion.Mark.morph))
        shown = departed.count == target.count && eased < 1 ? zip(departed, target).map { $0.blended(to: $1, by: eased) } : target
        return shown
    }

    /// `since` is the seconds since the state began, which only working's bloom and spin-up and idle's breaths read.
    private static func dots(for state: RickMarkState, at time: Double, since: Double, still: Bool) -> [MarkDot] {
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
                if !still && since < idleBreathing {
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
