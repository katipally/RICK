import CoreGraphics
import Foundation

/// One event of a pointer gesture, as data, so the order and fields of a gesture can be checked without posting anything.
struct PointerStep: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case move, down, up, drag }
    var kind: Kind
    /// Screen points, top-left origin. Also the window location stamped on the event.
    var point: CGPoint
    /// Field 0: gesture phase. Move 2, primer down 1, primer up 2, the gesture itself 3.
    var phase: Int64
    /// Field 1.
    var clickState: Int64
    /// Whether it is a primer, which Chromium counts as user activation without hitting any element.
    var primer = false
    /// Field 7: 3 is a touch, which clicks and primers use; 0 is a plain mouse, which a drag's own events use.
    var subtype: Int64 = 3
    /// Field 3: 0 is the left button, 1 the right.
    var button: Int64 = 0
    var delayAfter: Duration = .zero
}

enum PointerPlans {
    /// Where the off-screen primer goes: no window, so no element is hit.
    static let primerPoint = CGPoint(x: -1, y: -1)
    static let moveSettle = Duration.milliseconds(15)
    /// Long enough for Chromium to register the primer click before the real one.
    static let primerSettle = Duration.milliseconds(100)
    static let doubleClickGap = Duration.milliseconds(80)
    /// A drag source (a table row, Chromium pointer capture) arms its tracking in this time.
    static let dragArm = Duration.milliseconds(30)
    /// Time the target gets to take the last drag before the release.
    static let dropSettle = Duration.milliseconds(50)
    static let releaseSettle = Duration.milliseconds(100)
    static let maxClickPairs = 2
    static let maxDragSteps = 200

    private static let primers = [
        PointerStep(kind: .down, point: primerPoint, phase: 1, clickState: 1, primer: true, delayAfter: .milliseconds(1)),
        PointerStep(kind: .up, point: primerPoint, phase: 2, clickState: 1, primer: true, delayAfter: primerSettle)
    ]

    /// The background click recipe: a stamped move to prime hit-testing, an off-screen click that satisfies Chromium's user-activation gate, then the real
    /// down and up pairs. Every event is posted once. `primed` false is for the real pointer, which needs neither primer and must not be sent off-screen.
    /// O(count).
    static func click(at point: CGPoint, count: Int, primed: Bool = true) -> [PointerStep] {
        let pairs = min(max(count, 1), maxClickPairs)
        var steps = [PointerStep(kind: .move, point: point, phase: 2, clickState: 0, delayAfter: moveSettle)]
        if primed { steps += primers }
        for pair in 1...pairs {
            steps.append(PointerStep(kind: .down, point: point, phase: 3, clickState: Int64(pair), delayAfter: .milliseconds(1)))
            steps.append(PointerStep(kind: .up, point: point, phase: 3, clickState: Int64(pair), delayAfter: pair < pairs ? doubleClickGap : .zero))
        }
        return steps
    }

    /// The real pointer's clicks, with the pointer already on `point`: each press is held for its own time and the next press follows its gap. O(count).
    static func realClick(at point: CGPoint, count: Int, timing: ClickTiming) -> [PointerStep] {
        let pairs = min(max(count, 1), maxClickPairs, timing.holds.count)
        return (0..<pairs).flatMap { index in
            [PointerStep(kind: .down, point: point, phase: 3, clickState: Int64(index + 1), delayAfter: timing.holds[index]),
             PointerStep(kind: .up, point: point, phase: 3, clickState: Int64(index + 1), delayAfter: index + 1 < pairs ? timing.gaps[index] : .zero)]
        }
    }

    /// The same priming (unless not `primed`), then one down, `steps` linearly interpolated drags and one up. O(steps).
    static func drag(from start: CGPoint, to end: CGPoint, steps: Int, duration: Duration, primed: Bool = true) -> [PointerStep] {
        let count = min(max(steps, 1), maxDragSteps)
        let stepDelay = duration / count
        var plan = [PointerStep(kind: .move, point: start, phase: 2, clickState: 0, delayAfter: moveSettle)]
        if primed { plan += primers }
        plan.append(PointerStep(kind: .down, point: start, phase: 3, clickState: 1, subtype: 0, delayAfter: dragArm))
        for index in 1...count {
            let t = CGFloat(index) / CGFloat(count)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            plan.append(PointerStep(kind: .drag, point: point, phase: 3, clickState: 1, subtype: 0, delayAfter: index == count ? max(stepDelay, dropSettle) : stepDelay))
        }
        plan.append(PointerStep(kind: .up, point: end, phase: 3, clickState: 1, subtype: 0, delayAfter: releaseSettle))
        return plan
    }

    /// Wheel lines per notch on each axis. macOS reveals content above on a positive vertical delta and to the left on a positive horizontal
    /// one, so down and right are negative.
    static func wheel(direction: String, page: Bool) -> (vertical: Int32, horizontal: Int32)? {
        let lines = page ? pageLines : 1
        switch direction {
        case "down": return (-lines, 0)
        case "up": return (lines, 0)
        case "right": return (0, -lines)
        case "left": return (0, lines)
        default: return nil
        }
    }

    /// A page notch is a screenful-ish chunk, in wheel lines.
    static let pageLines: Int32 = 5
    static let wheelGap = Duration.milliseconds(30)
    static let maxNotches = 50
}

/// A window's live screen frame set against the screenshot pixels a model measured on. Pixel calls are refused unless the two describe one frame,
/// because reading window-local pixels as screen coordinates acts on whatever sits behind the window.
struct PixelFrame: Equatable, Sendable {
    /// Allowed difference between the capture's window size and the window now, in points: rounding, not a resize.
    static let sizeTolerance: CGFloat = 1.5

    enum Failure: Error, Equatable, Sendable {
        case resized(captured: CGSize, now: CGSize)
        case degenerate
    }

    let bounds: CGRect
    let pixelSize: CGSize

    /// `captured` is the window's bounds when the screenshot was taken; only its size is compared, so a window that moved still works.
    init(live bounds: CGRect, capture pixelSize: CGSize, captured: CGRect) throws {
        guard bounds.width > 0, bounds.height > 0, pixelSize.width > 0, pixelSize.height > 0 else { throw Failure.degenerate }
        guard abs(bounds.width - captured.width) <= Self.sizeTolerance, abs(bounds.height - captured.height) <= Self.sizeTolerance else {
            throw Failure.resized(captured: captured.size, now: bounds.size)
        }
        self.bounds = bounds; self.pixelSize = pixelSize
    }

    /// Screenshot pixels (top-left origin) to screen points.
    func screenPoint(x: Double, y: Double) -> CGPoint {
        CGPoint(x: bounds.minX + CGFloat(x) * bounds.width / pixelSize.width, y: bounds.minY + CGFloat(y) * bounds.height / pixelSize.height)
    }

    func contains(_ point: CGPoint) -> Bool { bounds.contains(point) }
}
