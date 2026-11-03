import AppKit
import RCore
import SwiftUI

enum RickMarkState: Equatable {
    case idle
    /// One level (0...1) per band. Any count is averaged down to the dot count.
    case listening(bands: [Float])
    case thinking
    case speaking(level: Float)
    case success
    case failure

    fileprivate var flashTint: Color? {
        switch self {
        case .success: .rickSuccess
        case .failure: .rickError
        default: nil
        }
    }
}

/// Rick's mark and his presence indicator: the dots of `MarkGeometry`, sized from whatever square the view is given.
/// Idle breathes, listening scales each dot with one band, thinking chases a light around the ring, speaking pulses with the voice,
/// success and failure flash a tint. Under Reduce Motion nothing travels or breathes: audio still sets dot size (unsmoothed),
/// thinking fades the whole ring in and out, and the flash is a plain tint.
struct RickMark: View {
    private let state: () -> RickMarkState
    private let isIdle: Bool
    private let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pose = RickMarkPose()

    init(state: RickMarkState = .idle, color: Color = .rickTextPrimary) {
        self.state = { state }
        isIdle = state == .idle
        self.color = color
    }

    /// For a state that changes every frame, like the voice's bands: `state` is read from the mark's own timeline, so the views around it never redraw for it.
    init(live state: @escaping () -> RickMarkState, color: Color = .rickTextPrimary) {
        self.state = state
        isIdle = false
        self.color = color
    }

    var body: some View {
        let accent = Color.rickAccent, base = color
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 30.0 : 1.0 / 60.0, paused: reduceMotion && isIdle)) { context in
            let current = state()
            let frame = pose.advance(to: context.date.timeIntervalSinceReferenceDate, state: current, reduceMotion: reduceMotion)
            let tint = current.flashTint
            Canvas { canvas, size in
                let side = min(size.width, size.height)
                let origin = CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2)
                for (index, dot) in MarkGeometry.dots.enumerated() {
                    let radius = side * dot.radius * frame.scale[index]
                    let rect = CGRect(x: origin.x + side * dot.x - radius, y: origin.y + side * dot.y - radius, width: 2 * radius, height: 2 * radius)
                    canvas.opacity = frame.opacity[index]
                    canvas.fill(Path(ellipseIn: rect), with: .color(dot.isAccent ? accent : base))
                    if let tint {
                        canvas.opacity = frame.opacity[index] * frame.flash
                        canvas.fill(Path(ellipseIn: rect), with: .color(tint))
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Per-frame dot sizes and brightness, eased toward what the state asks for so a state change never jumps. Advanced from the mark's
/// timeline, so nothing runs while it is paused. Under Reduce Motion the easing is skipped.
private final class RickMarkPose {
    struct Frame { var scale: [CGFloat]; var opacity: [CGFloat]; var flash: CGFloat }

    private static let count = MarkGeometry.dots.count
    private var scale = [Double](repeating: 1, count: RickMarkPose.count)
    private var opacity = [Double](repeating: 1, count: RickMarkPose.count)
    private var clock: Double?
    private var flashStart: Double?

    func advance(to now: Double, state: RickMarkState, reduceMotion: Bool) -> Frame {
        let frames = min(now - (clock ?? now), 0.1) * 60
        clock = now

        var flash = 0.0
        if state.flashTint != nil {
            flashStart = flashStart ?? now
            flash = max(0, 1 - (now - flashStart!) / RickMotion.Mark.flash)
        } else { flashStart = nil }

        let (growth, brightness) = Self.targets(for: state, at: now, flash: flash, reduceMotion: reduceMotion)
        for dot in 0 ..< Self.count {
            let rising = growth[dot] > scale[dot] - 1
            let ease = reduceMotion ? 1 : 1 - pow(1 - (rising ? RickMotion.Mark.attack : RickMotion.Mark.release), frames)
            scale[dot] += (1 + growth[dot] - scale[dot]) * ease
            opacity[dot] += (brightness[dot] - opacity[dot]) * (reduceMotion ? 1 : 1 - pow(1 - RickMotion.Mark.release, frames))
        }
        return Frame(scale: scale.map { CGFloat($0) }, opacity: opacity.map { CGFloat($0) }, flash: CGFloat(flash))
    }

    /// Growth over resting size and opacity, per dot.
    private static func targets(for state: RickMarkState, at time: Double, flash: Double, reduceMotion: Bool) -> (growth: [Double], opacity: [Double]) {
        let still = [Double](repeating: 0, count: count), lit = [Double](repeating: 1, count: count)
        let cycle = 2 * Double.pi * time
        switch state {
        case .idle:
            return reduceMotion ? (still, lit) : ([Double](repeating: RickMotion.Mark.breathGrowth * sin(cycle / RickMotion.Mark.breathPeriod), count: count), lit)
        case .listening(let bands):
            return (resample(bands).map { Double($0) * RickMotion.Mark.audioGrowth }, lit)
        case .speaking(let level):
            let loud = Double(min(max(level, 0), 1)) * RickMotion.Mark.audioGrowth
            return ((0 ..< count).map { reduceMotion ? loud : loud * (0.7 + 0.3 * sin(cycle / RickMotion.Mark.speakPeriod - 2 * .pi * Double($0) / Double(count))) }, lit)
        case .thinking:
            if reduceMotion { return (still, [Double](repeating: 0.65 + 0.35 * sin(cycle / (2 * RickMotion.Mark.chasePeriod)), count: count)) }
            let head = time / RickMotion.Mark.chasePeriod * Double(count)
            let lap = Double(count)
            let glow = (0 ..< count).map { exp(-(((head - Double($0)).truncatingRemainder(dividingBy: lap) + lap).truncatingRemainder(dividingBy: lap)) / RickMotion.Mark.chaseTail) }
            return (glow.map { $0 * RickMotion.Mark.breathGrowth * 4 }, glow.map { RickMotion.Mark.dimmest + (1 - RickMotion.Mark.dimmest) * $0 })
        case .success, .failure:
            return ([Double](repeating: reduceMotion ? 0 : RickMotion.Mark.flashGrowth * flash, count: count), lit)
        }
    }

    /// Averages `bands` into one value per dot: O(n).
    private static func resample(_ bands: [Float]) -> [Float] {
        (0 ..< count).map { dot in
            let lower = dot * bands.count / count, upper = max(lower + 1, (dot + 1) * bands.count / count)
            guard lower < bands.count else { return 0 }
            let slice = bands[lower ..< min(upper, bands.count)]
            return min(max(slice.reduce(0, +) / Float(slice.count), 0), 1)
        }
    }
}

extension NSImage {
    /// The mark as a template image, for the menu bar: one color, so the system tints it for light, dark and a highlighted item.
    static func rickMark(side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { bounds in
            NSColor.black.setFill()
            for dot in MarkGeometry.dots {
                let radius = dot.radius * bounds.width
                NSBezierPath(ovalIn: NSRect(x: dot.x * bounds.width - radius, y: dot.y * bounds.height - radius, width: 2 * radius, height: 2 * radius)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
