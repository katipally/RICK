import CoreGraphics
import Foundation

/// SplitMix64, so a seed always gives the same motion and typing. O(1) per draw.
struct SeededRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }

    mutating func uniform(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }

    /// Box-Muller.
    mutating func normal() -> Double { (-2 * log(1 - unit())).squareRoot() * cos(2 * .pi * unit()) }

    /// A lognormal draw whose own mean and standard deviation are the arguments, in the unit of the caller.
    mutating func lognormal(_ mean: Double, _ deviation: Double) -> Double {
        let ratio = (deviation * deviation) / (mean * mean)
        return mean / (1 + ratio).squareRoot() * exp(normal() * log(1 + ratio).squareRoot())
    }

    mutating func chance(_ probability: Double) -> Bool { unit() < probability }
}

/// A pointer path with its clock. `samples` run from `from` at t = 0 to the aim point at `arrival`, about every 8 ms, so a player that reads
/// the wall clock can show the same path the real pointer takes. Every sample is in screen points, top-left origin, like event locations.
public struct MotionPlan: Sendable {
    /// What a person aiming at this target would take by Fitts' law, in seconds. The path may run past it by the length of a correction.
    public let duration: TimeInterval
    /// When the pointer is on the aim point for good: the time of the last sample. A click goes out then.
    public let arrival: TimeInterval
    public let samples: [(t: TimeInterval, point: CGPoint)]

    public var start: CGPoint { samples[0].point }
    public var end: CGPoint { samples[samples.count - 1].point }

    /// Where the pointer is at `t` seconds, interpolated between samples and held at the ends. O(log samples).
    public func point(at t: TimeInterval) -> CGPoint {
        guard t > samples[0].t else { return start }
        guard t < arrival else { return end }
        var low = 0, high = samples.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if samples[mid].t <= t { low = mid } else { high = mid }
        }
        let (a, b) = (samples[low], samples[high])
        let k = CGFloat((t - a.t) / max(b.t - a.t, .leastNonzeroMagnitude))
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * k, y: a.point.y + (b.point.y - a.point.y) * k)
    }

    /// The same path stretched or squeezed to `total` seconds. O(samples).
    func retimed(to total: TimeInterval) -> MotionPlan {
        guard arrival > 0, total > 0 else { return self }
        let k = total / arrival
        return MotionPlan(duration: duration * k, arrival: total, samples: samples.map { ($0.t * k, $0.point) })
    }
}

/// Plans how a hand moves a pointer: Fitts' law for the time, a curved path with a lognormal speed profile, a fading tremor, now and then a small
/// overshoot with a correction, and a landing that scatters around the aim point before settling exactly on it. Pure: no clock, no events.
public enum HumanMotion {
    public static let sampleRate = 120.0
    /// Fitts' law, in seconds: a + b * log2(distance / width + 1).
    static let fittsA = 0.2, fittsB = 0.15
    /// Clamp on the Fitts time, so a far target is not slow and a near one is still seen to move.
    public static let durationRange: ClosedRange<TimeInterval> = 0.15...0.7
    public static let defaultTargetWidth: CGFloat = 24
    /// Largest sideways bend of the arc, as a fraction of the distance.
    static let maxBend = 0.12
    static let overshootProbability = 0.2
    /// Overshoots only happen on moves this long, in points, and never exceed `maxOvershoot`.
    static let overshootMinDistance: CGFloat = 120
    static let maxOvershoot: CGFloat = 12

    /// `targetWidth` is the smaller side of what is aimed at. `overshoot` false suits a drag, whose end must not pass the drop point. O(distance / 120 Hz).
    public static func plan(from: CGPoint, to: CGPoint, targetWidth: CGFloat = defaultTargetWidth, seed: UInt64, overshoot: Bool = true) -> MotionPlan {
        let dx = Double(to.x - from.x), dy = Double(to.y - from.y)
        let distance = hypot(dx, dy)
        guard distance >= 1 else { return MotionPlan(duration: 0, arrival: 0, samples: [(0, to)]) }
        var rng = SeededRandom(seed: seed)
        let width = max(targetWidth.isFinite ? Double(targetWidth) : Double(defaultTargetWidth), 1)
        let fitts = fittsA + fittsB * log2(distance / width + 1)
        let duration = min(max(fitts * rng.lognormal(1, 0.12), durationRange.lowerBound), durationRange.upperBound)
        let (ux, uy) = (dx / distance, dy / distance)
        let (nx, ny) = (-uy, ux)

        let over = overshoot && distance >= Double(overshootMinDistance) && rng.chance(overshootProbability)
            ? min(distance * rng.uniform(0.02, 0.05), Double(maxOvershoot)) : 0
        // A cubic with both control points h to the side bulges 0.75 h, so h = bend / 0.75 keeps the arc inside `maxBend`.
        let side = rng.uniform(-maxBend, maxBend) * distance / 0.75
        let (bend1, bend2) = (side * rng.uniform(0.85, 1), side * rng.uniform(0.85, 1))
        let reach = distance + over
        let p1 = (x: Double(from.x) + ux * reach * 0.3 + nx * bend1, y: Double(from.y) + uy * reach * 0.3 + ny * bend1)
        let p2 = (x: Double(from.x) + ux * reach * 0.7 + nx * bend2, y: Double(from.y) + uy * reach * 0.7 + ny * bend2)
        let p3 = (x: Double(to.x) + ux * over, y: Double(to.y) + uy * over)

        let primary = (mu: rng.uniform(-1.05, -0.75), sigma: rng.uniform(0.3, 0.42))
        let correction = (start: duration * rng.uniform(0.8, 0.92), length: max(0.09 + over * 0.003, 0.05) * rng.lognormal(1, 0.15),
                          mu: rng.uniform(-1, -0.7), sigma: rng.uniform(0.3, 0.42))
        let total = over > 0 ? max(duration, correction.start + correction.length) : duration

        let tremor = (0..<3).map { _ in (hz: 10 * rng.uniform(0.8, 1.25), px: rng.uniform(0, 2 * .pi), py: rng.uniform(0, 2 * .pi)) }
        let scatterLimit = min(max(Double(width) * 0.1, 1), 2)
        let scatterRadius = min(abs(rng.normal()) * 0.9, scatterLimit), scatterAngle = rng.uniform(0, 2 * .pi)
        let scatter = (x: scatterRadius * cos(scatterAngle), y: scatterRadius * sin(scatterAngle))

        func position(_ t: Double) -> CGPoint {
            let s = progress(t / duration, mu: primary.mu, sigma: primary.sigma)
            let r = 1 - s, a = 3 * r * r * s, b = 3 * r * s * s, c = s * s * s
            var x = r * r * r * Double(from.x) + a * p1.x + b * p2.x + c * p3.x
            var y = r * r * r * Double(from.y) + a * p1.y + b * p2.y + c * p3.y
            if over > 0 {
                let back = progress((t - correction.start) / correction.length, mu: correction.mu, sigma: correction.sigma)
                x -= ux * over * back
                y -= uy * over * back
            }
            // The landing error holds while the hand closes in and is taken out over the last fifth, so the last sample is the aim.
            let late = min(max((t / total - 0.78) / 0.22, 0), 1)
            let carry = s * (1 - late * late * (3 - 2 * late))
            x += scatter.x * carry
            y += scatter.y * carry
            let fade = (1 - t / total).squareRoot() * 0.5 / 3
            for shake in tremor {
                x += sin(2 * .pi * shake.hz * t + shake.px) * fade
                y += sin(2 * .pi * shake.hz * t + shake.py) * fade
            }
            return CGPoint(x: x, y: y)
        }

        let steps = Int(total * sampleRate)
        var samples: [(t: TimeInterval, point: CGPoint)] = [(0, from)]
        for index in 1...max(steps, 1) {
            let t = Double(index) / sampleRate
            if t < total - 0.0005 { samples.append((t, position(t))) }
        }
        samples.append((total, to))
        return MotionPlan(duration: duration, arrival: total, samples: samples)
    }

    /// Progress 0...1 of one stroke at `u` of its time: the lognormal CDF, scaled to reach 1 at u = 1. Speed starts quickly and has a long, slow tail.
    /// Never decreases.
    static func progress(_ u: Double, mu: Double, sigma: Double) -> Double {
        guard u > 0 else { return 0 }
        guard u < 1 else { return 1 }
        func cdf(_ v: Double) -> Double { 0.5 * (1 + erf((log(v) - mu) / (sigma * 2.0.squareRoot()))) }
        return min(cdf(u) / cdf(1), 1)
    }
}

/// How long a person takes over the parts of a click, drawn once per click.
struct ClickTiming: Equatable, Sendable {
    /// From the pointer arriving to the first press.
    var reaction: Duration
    /// Press to release, one per click.
    var holds: [Duration]
    /// Release to the next press, one fewer than `holds`.
    var gaps: [Duration]

    /// Down to the next down stays inside `doubleClickInterval` (seconds), the system's window for two clicks to be one.
    static func make(count: Int, seed: UInt64, doubleClickInterval: TimeInterval) -> ClickTiming {
        var rng = SeededRandom(seed: seed)
        let budget = max(doubleClickInterval * 800, 0)
        let holdCap = min(160, budget / 2)
        let holds = (0..<count).map { _ in clamped(rng.lognormal(90, 15), min(50, holdCap), holdCap) }
        let gaps = holds.dropLast().map { hold in
            let cap = max(budget - hold, 0)
            return clamped(rng.lognormal(100, 15), min(60, cap), cap)
        }
        return ClickTiming(reaction: seconds(clamped(rng.lognormal(80, 20), 40, 200)), holds: holds.map(seconds), gaps: gaps.map(seconds))
    }

    private static func clamped(_ milliseconds: Double, _ low: Double, _ high: Double) -> Double { min(max(milliseconds, low), max(high, low)) }
    private static func seconds(_ milliseconds: Double) -> Duration { .seconds(milliseconds / 1000) }
}

/// The still moments of a drag around its path.
struct DragTiming: Equatable, Sendable {
    /// Button down to the first movement.
    var preHold: Duration
    /// Arrived to release, so the target takes the last drag.
    var settle: Duration

    static func make(seed: UInt64) -> DragTiming {
        var rng = SeededRandom(seed: seed)
        func seconds(_ mean: Double, _ deviation: Double, _ low: Double, _ high: Double) -> Duration {
            .seconds(min(max(rng.lognormal(mean, deviation), low), high) / 1000)
        }
        return DragTiming(preHold: seconds(110, 25, 60, 220), settle: seconds(70, 15, 40, 140))
    }
}
