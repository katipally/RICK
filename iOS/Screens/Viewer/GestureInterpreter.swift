import CoreGraphics
import Foundation

/// Turns the touches on a surface into what the person meant. Pure: no UIKit and no coordinates of its own. Feed `update` the full set of touches after every UIKit callback,
/// and `tick` once per display frame for the hold timer. Time is injected, in seconds.
/// Once a gesture commits it never changes into another one, and everything is ignored until all fingers lift. A finger count that changes before a commit begins again with the new set.
struct GestureInterpreter {
    struct Motion: Equatable {
        var at: CGPoint
        var delta: CGPoint
        /// Finger speed in points per second over the last `velocityWindow`.
        var speed: CGFloat
    }

    enum Intent: Equatable {
        /// A finger landed.
        case touched
        case tap(CGPoint), doubleTap(CGPoint), twoFingerTap(CGPoint)
        case holdStart(CGPoint), holdMove(Motion), holdEnd
        case move(Motion)
        case scroll(Motion)
        /// Finger velocity at the lift, in points per second.
        case scrollEnd(CGPoint)
        /// `factor` is relative to the last intent, so a consumer applies it as it comes.
        case pinch(factor: CGFloat, anchor: CGPoint)
        case pan(CGPoint)
    }

    static let holdDelay = 0.30
    static let tapWindow = holdDelay
    static let twoFingerTapWindow = 0.30
    static let doubleTapWindow = 0.30
    /// Travel that still counts as holding still, in points.
    static let tapSlop: CGFloat = 8
    static let doubleTapSlop: CGFloat = 24
    static let scrollSlop: CGFloat = 10
    /// The span of two fingers must change by this much, as |log(ratio)|, to be a pinch.
    static let pinchSlop: CGFloat = 0.10
    static let velocityWindow = 0.08

    private enum Phase { case idle, pending, held, moving, pinching, scrolling, panning, done }

    private var phase = Phase.idle
    private var count = 0
    private var peak = 0
    /// Fingers are lifting before any commit, which is how a two-finger tap ends.
    private var releasing = false
    private var started = 0.0
    private var origin = CGPoint.zero
    private var current = CGPoint.zero
    private var last = CGPoint.zero
    private var span: CGFloat = 0
    private var lastSpan: CGFloat = 0
    private var samples: [(time: TimeInterval, point: CGPoint)] = []
    private var lastTap: (time: TimeInterval, point: CGPoint)?

    var isBusy: Bool { phase != .idle }

    mutating func update(_ points: [CGPoint], at now: TimeInterval) -> [Intent] {
        var out: [Intent] = []
        let before = count
        count = points.count
        if count > before { out.append(.touched) }
        guard count > 0 else {
            lift(at: now, into: &out)
            phase = .idle
            releasing = false
            samples = []
            return out
        }
        let center = Self.centroid(points)
        let spread = Self.spread(points, around: center)
        if count == before { sample(center, at: now) }
        switch phase {
        case .idle: begin(center, spread, at: now)
        case .done: break
        case .pending:
            if count > before {
                if releasing { phase = .done } else { begin(center, spread, at: now) }
            } else if count < before {
                releasing = true
            } else if !releasing {
                current = center
                commit(center, spread, at: now, into: &out)
            }
        case .held:
            if count != before { out.append(.holdEnd); phase = .done } else if let motion = follow(center, at: now) { out.append(.holdMove(motion)) }
        case .moving:
            if count != before { phase = .done } else if let motion = follow(center, at: now) { out.append(.move(motion)) }
        case .scrolling:
            if count != before { out.append(.scrollEnd(velocity(at: now))); phase = .done } else if let motion = follow(center, at: now) { out.append(.scroll(motion)) }
        case .panning:
            if count != before { phase = .done } else if center != last { out.append(.pan(center - last)); last = center }
        case .pinching:
            if count != before {
                phase = .done
            } else if spread > 0, lastSpan > 0, spread != lastSpan {
                out.append(.pinch(factor: spread / lastSpan, anchor: center))
                lastSpan = spread
            }
        }
        return out
    }

    /// A finger still down after `holdDelay` presses the button.
    mutating func tick(at now: TimeInterval) -> [Intent] {
        guard phase == .pending, !releasing, count == 1, now - started >= Self.holdDelay else { return [] }
        phase = .held
        last = current
        return [.holdStart(current)]
    }

    /// UIKit took the touches away: a held button is released.
    mutating func cancel() -> [Intent] {
        let out: [Intent] = phase == .held ? [.holdEnd] : phase == .scrolling ? [.scrollEnd(.zero)] : []
        (phase, count, releasing, samples) = (.idle, 0, false, [])
        return out
    }

    private mutating func begin(_ center: CGPoint, _ spread: CGFloat, at now: TimeInterval) {
        phase = .pending
        releasing = false
        started = now
        peak = count
        (origin, current, last) = (center, center, center)
        (span, lastSpan) = (spread, spread)
        samples = []
        sample(center, at: now)
    }

    private mutating func commit(_ center: CGPoint, _ spread: CGFloat, at now: TimeInterval, into out: inout [Intent]) {
        switch count {
        case 1 where (center - origin).length > Self.tapSlop:
            phase = .moving
            out.append(.move(Motion(at: center, delta: center - origin, speed: speed(at: now))))
        case 2:
            if span > 0, spread > 0, abs(log(spread / span)) > Self.pinchSlop {
                phase = .pinching
                out.append(.pinch(factor: spread / span, anchor: center))
                lastSpan = spread
            } else if (center - origin).length > Self.scrollSlop {
                phase = .scrolling
                out.append(.scroll(Motion(at: center, delta: center - origin, speed: speed(at: now))))
            }
        case 3 where (center - origin).length > Self.scrollSlop:
            phase = .panning
            out.append(.pan(center - origin))
        case 4...:
            phase = .done
        default: return
        }
        last = center
    }

    private mutating func lift(at now: TimeInterval, into out: inout [Intent]) {
        switch phase {
        case .pending where peak == 1 && now - started <= Self.tapWindow:
            if let previous = lastTap, now - previous.time <= Self.doubleTapWindow, (current - previous.point).length <= Self.doubleTapSlop {
                lastTap = nil
                out.append(.doubleTap(current))
            } else {
                lastTap = (now, current)
                out.append(.tap(current))
            }
        case .pending where peak == 2 && now - started <= Self.twoFingerTapWindow: out.append(.twoFingerTap(current))
        case .held: out.append(.holdEnd)
        case .scrolling: out.append(.scrollEnd(velocity(at: now)))
        default: break
        }
    }

    private mutating func follow(_ center: CGPoint, at now: TimeInterval) -> Motion? {
        guard center != last else { return nil }
        defer { last = center }
        return Motion(at: center, delta: center - last, speed: speed(at: now))
    }

    private mutating func sample(_ point: CGPoint, at now: TimeInterval) {
        samples.append((now, point))
        samples.removeAll { now - $0.time > Self.velocityWindow }
    }

    private func velocity(at now: TimeInterval) -> CGPoint {
        let live = samples.filter { now - $0.time <= Self.velocityWindow }
        guard let first = live.first, let end = live.last, end.time > first.time else { return .zero }
        return (end.point - first.point) / CGFloat(end.time - first.time)
    }

    private func speed(at now: TimeInterval) -> CGFloat { velocity(at: now).length }

    private static func centroid(_ points: [CGPoint]) -> CGPoint {
        points.reduce(.zero, +) / CGFloat(points.count)
    }

    /// Mean distance from the centroid, which for two fingers is half their separation.
    private static func spread(_ points: [CGPoint], around center: CGPoint) -> CGFloat {
        points.reduce(0) { $0 + ($1 - center).length } / CGFloat(points.count)
    }
}

/// Eases from `low` to `high` as `speed` crosses `range`, smoothly at both ends.
func smoothGain(_ speed: CGFloat, over range: ClosedRange<CGFloat>, from low: CGFloat, to high: CGFloat) -> CGFloat {
    let t = min(max((speed - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
    return low + (high - low) * t * t * (3 - 2 * t)
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, k: CGFloat) -> CGPoint { CGPoint(x: a.x * k, y: a.y * k) }
    static func / (a: CGPoint, k: CGFloat) -> CGPoint { CGPoint(x: a.x / k, y: a.y / k) }
    var length: CGFloat { hypot(x, y) }
}
