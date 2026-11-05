import AppKit
import RCore
import SwiftUI

enum RickMarkState: Equatable {
    case idle
    /// One level (0...1) per band. Any count is reduced to the dot count, each dot taking the loudest band it spans.
    case listening(bands: [Float])
    case working
    case speaking(level: Float)
    case complete
    case error

    fileprivate enum Kind { case idle, listening, working, speaking, complete, error }

    fileprivate var kind: Kind {
        switch self {
        case .idle: .idle
        case .listening: .listening
        case .working: .working
        case .speaking: .speaking
        case .complete: .complete
        case .error: .error
        }
    }

    fileprivate var glow: Color {
        switch self {
        case .complete: .rickSuccess
        case .error: .rickError
        default: .rickAccent
        }
    }
}

/// Rick's mark and his presence indicator: six dots that gather into a shape for each state, sized from whatever square the view is given.
/// Idle breathes on a ring, listening stands the dots in a row of capsules that rise and fall with each band like an equalizer, working sends a pulse around the ring,
/// speaking waves the row with the voice, complete draws a check and error a cross. A change of state morphs between the shapes.
/// Under Reduce Motion nothing travels, breathes or morphs: audio still sets dot size (unsmoothed) and working fades the whole ring in and out.
struct RickMark: View {
    private let state: () -> RickMarkState
    private let isStill: Bool
    private let frameInterval: TimeInterval
    private let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pose = RickMarkPose()

    /// The part of the design square the canvas shows: the ring and every shape, with room for the glow.
    private static let span = 80.0
    private static let glowStrength = 1.5
    /// Blur radius in design units and the opacity each halo adds at full glow: a broad faint one under a small bright one.
    private static let halos: [(blur: CGFloat, opacity: Double)] = [(6, 0.15), (2.3, 0.35)]
    private static let outlines = MarkGeometry.dots.map { Path(MarkGeometry.outline(variant: $0.variant)) }

    init(state: RickMarkState = .idle, color: Color = .rickTextPrimary) {
        self.state = { state }
        isStill = state.kind == .idle || state.kind == .complete || state.kind == .error
        frameInterval = state.kind == .listening || state.kind == .speaking ? RickMotion.Mark.voiceFrameInterval : RickMotion.Mark.calmFrameInterval
        self.color = color
    }

    /// For a state that changes every frame, like the voice's bands: `state` is read from the mark's own timeline, so the views around it never redraw for it.
    init(live state: @escaping () -> RickMarkState, color: Color = .rickTextPrimary) {
        self.state = state
        isStill = false
        frameInterval = RickMotion.Mark.voiceFrameInterval
        self.color = color
    }

    var body: some View {
        let base = color
        TimelineView(.animation(minimumInterval: reduceMotion ? RickMotion.Mark.calmFrameInterval : frameInterval, paused: reduceMotion && isStill)) { context in
            let current = state()
            let dots = pose.advance(to: context.date.timeIntervalSinceReferenceDate, state: current, reduceMotion: reduceMotion)
            let tint = current.glow
            Canvas { canvas, size in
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
                            layer.fill(path, with: .color(tint.opacity(min(1, Self.glowStrength * halo.opacity) * dot.opacity)))
                        }
                    }
                }
                for (path, dot) in zip(paths, dots) { canvas.fill(path, with: .color(base.opacity(dot.opacity))) }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// One dot of a shape, in the design square. `sx` and `sy` stretch its outline and `reach` pulls it into a capsule, in radii.
private struct MarkDot {
    var x: Double, y: Double, radius: Double
    var sx = 1.0, sy = 1.0, reach = 0.0, opacity = 1.0

    var placement: CGAffineTransform { CGAffineTransform(a: radius * sx, b: 0, c: 0, d: radius * sy, tx: x, ty: y) }

    func blended(to other: Self, by amount: Double) -> Self {
        func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * amount }
        return Self(x: mix(x, other.x), y: mix(y, other.y), radius: mix(radius, other.radius),
                    sx: mix(sx, other.sx), sy: mix(sy, other.sy), reach: mix(reach, other.reach), opacity: mix(opacity, other.opacity))
    }
}

/// The dots each frame: the state's shape at that moment, blended from wherever the dots were when the state changed so a change never jumps.
/// Advanced from the mark's timeline, so nothing runs while it is paused.
private final class RickMarkPose {
    private static let count = MarkGeometry.dots.count
    private static let check: [(Double, Double)] = [(18, 49), (29, 61), (40, 72), (51, 59), (64, 45), (77, 31)]
    private static let cross: [(Double, Double)] = [(35, 35), (48, 48), (65, 65), (65, 35), (35, 65), (52, 52)]

    private var kind: RickMarkState.Kind?
    private var departed = [MarkDot]()
    private var shown = [MarkDot]()
    private var changed = -Double.infinity
    private var clock: Double?
    private var levels = [Double](repeating: 0, count: RickMarkPose.count)

    func advance(to now: Double, state: RickMarkState, reduceMotion: Bool) -> [MarkDot] {
        let elapsed = min(now - (clock ?? now), 0.1)
        clock = now

        if let kind, kind != state.kind { departed = shown; changed = now }
        kind = state.kind

        let aim = Self.audio(for: state)
        for dot in 0 ..< Self.count {
            let seconds = aim[dot] > levels[dot] ? RickMotion.Mark.attackSeconds : RickMotion.Mark.releaseSeconds
            levels[dot] += (aim[dot] - levels[dot]) * (reduceMotion ? 1 : 1 - exp(-elapsed / seconds))
        }

        let target = Self.dots(for: state, levels: levels, at: now, still: reduceMotion)
        let progress = reduceMotion ? 1 : min(max((now - changed) / RickMotion.Mark.morph, 0), 1)
        // Smoothstep: no speed at either end of a change.
        let eased = progress * progress * (3 - 2 * progress)
        shown = departed.count == target.count && eased < 1 ? zip(departed, target).map { $0.blended(to: $1, by: eased) } : target
        return shown
    }

    /// The level each dot is driven by: nothing but listening and speaking carry any.
    private static func audio(for state: RickMarkState) -> [Double] {
        switch state {
        case .listening(let bands): resample(bands).map(Double.init)
        case .speaking(let level): [Double](repeating: Double(min(max(level, 0), 1)), count: count)
        default: silence
        }
    }

    private static let silence = [Double](repeating: 0, count: count)

    private static func dots(for state: RickMarkState, levels: [Double], at time: Double, still: Bool) -> [MarkDot] {
        let wave = 2 * Double.pi * time / RickMotion.Mark.speakPeriod
        return (0 ..< count).map { index in
            let i = Double(index), angle = -Double.pi / 2 + i * Double.pi / 3
            var ring = MarkGeometry.ringRadius, radius = MarkGeometry.dotRadius
            var x = 0.0, y = 0.0, sx = 1.0, reach = 0.0, opacity = 1.0
            var onRing = true
            switch state {
            case .idle:
                if !still {
                    let breath = sin(2 * Double.pi * time / RickMotion.Mark.breathPeriod)
                    ring += 1.05 * breath
                    radius *= 1 + RickMotion.Mark.breathGrowth * breath
                }
            case .working:
                if still {
                    opacity = RickMotion.Mark.dimmest + (1 - RickMotion.Mark.dimmest) * (0.5 + 0.5 * sin(2 * Double.pi * time / RickMotion.Mark.chasePeriod))
                } else {
                    let phase = (time / RickMotion.Mark.chasePeriod + i / 6).truncatingRemainder(dividingBy: 1)
                    let pulse = exp(-pow((phase - 0.35) / 0.24, 2))
                    ring += 1.1 * pulse
                    radius = 5.2 + 3.3 * pulse
                }
            case .listening:
                onRing = false
                (x, y) = (20 + i * 12, 50)
                sx = 0.66
                reach = RickMotion.Mark.barRest + (RickMotion.Mark.barPeak - RickMotion.Mark.barRest) * pow(levels[index], RickMotion.Mark.audioCurve)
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
            return MarkDot(x: x, y: y, radius: radius, sx: sx, reach: reach, opacity: opacity)
        }
    }

    /// The loudest of the bands each dot spans, one value per dot: O(n). Averaging would blunt a single strong band into a bar that barely moves.
    private static func resample(_ bands: [Float]) -> [Float] {
        (0 ..< count).map { dot in
            let lower = dot * bands.count / count, upper = max(lower + 1, (dot + 1) * bands.count / count)
            guard lower < bands.count else { return 0 }
            let slice = bands[lower ..< min(upper, bands.count)]
            return min(max(slice.max() ?? 0, 0), 1)
        }
    }
}

extension NSImage {
    /// The resting mark as a template image, for the menu bar: one color, so the system tints it for light, dark and a highlighted item.
    static func rickMark(side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { bounds in
            NSColor.black.setFill()
            let unit = min(bounds.width, bounds.height) / MarkGeometry.restSpan
            for dot in MarkGeometry.dots {
                var place = CGAffineTransform(translationX: bounds.midX, y: bounds.midY).scaledBy(x: unit, y: unit)
                    .translatedBy(x: dot.x - MarkGeometry.side / 2, y: dot.y - MarkGeometry.side / 2).scaledBy(x: dot.radius, y: dot.radius)
                if let placed = MarkGeometry.outline(variant: dot.variant).copy(using: &place) { NSBezierPath(cgPath: placed).fill() }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
