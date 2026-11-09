import CoreGraphics
import Foundation

/// Something the cursor shows beside the arrow while it lasts.
enum CursorActivity: Sendable {
    /// The user's own pointer or keyboard is driving the app, so the cursor shows Rick's name and stays visible over the app.
    case realInput
    case typing
}

/// Rick's own cursor, the one drawn by the overlay. It shows where an action lands; in the background the user's pointer never moves. Points are
/// screen points, top-left origin, the space `CGWindowList` bounds and event locations use.
protocol ComputerCursor: Sendable {
    /// Animates from where the cursor was to `point`. Returns when it arrives, or at once when the task is cancelled.
    func glide(to point: CGPoint) async
    /// Puts the cursor at `point` without animation, for each step of a gesture whose own pacing is the animation.
    func place(at point: CGPoint) async
    func pulse() async
    func begin(_ activity: CursorActivity) async
    func end(_ activity: CursorActivity) async
}

extension ComputerCursor {
    func begin(_ activity: CursorActivity) async {}
    func end(_ activity: CursorActivity) async {}
}

struct NoComputerCursor: ComputerCursor {
    func glide(to point: CGPoint) async {}
    func place(at point: CGPoint) async {}
    func pulse() async {}
}

enum CursorMotion {
    static let frame = Duration.milliseconds(16)
    /// Screen points covered per frame at cruising speed; short hops still take a few frames so they read as motion.
    static let pointsPerFrame: CGFloat = 64
    static let minFrames = 3
    /// A glide never takes longer than about a fifth of a second, however far the cursor travels: it is only a cue, and every action waits for it.
    static let maxFrames = 12

    /// Positions from `start` (exclusive) to `end` (inclusive), eased in and out. O(frames), frames at most `maxFrames`.
    static func path(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        let distance = hypot(end.x - start.x, end.y - start.y)
        let frames = min(max(Int((distance / pointsPerFrame).rounded(.up)), minFrames), maxFrames)
        return (1...frames).map { index in
            let t = CGFloat(index) / CGFloat(frames)
            let eased = t * t * (3 - 2 * t)
            return CGPoint(x: start.x + (end.x - start.x) * eased, y: start.y + (end.y - start.y) * eased)
        }
    }
}

/// Drives `DesktopOverlay`. The overlay is main-actor, so this is too; callers reach it with `await`. It is also the motion that shows plans, because
/// the overlay plays them by the display's clock rather than from a task.
@MainActor
final class OverlayComputerCursor: ComputerCursor, ComputerMotion {
    private let overlay: DesktopOverlay
    private var at: CGPoint?

    init(_ overlay: DesktopOverlay) { self.overlay = overlay }

    func glide(to point: CGPoint) async {
        // Nothing to glide from on the first move of a turn, so the cursor appears at the target.
        guard let start = at else { return place(at: point) }
        for step in CursorMotion.path(from: start, to: point) {
            guard !Task.isCancelled else { break }
            place(at: step)
            try? await Task.sleep(for: CursorMotion.frame)
        }
        place(at: point)
    }

    func place(at point: CGPoint) {
        at = point
        overlay.move(to: point)
    }

    func pulse() { overlay.pulse() }

    func begin(_ activity: CursorActivity) { overlay.begin(activity) }

    func end(_ activity: CursorActivity) { overlay.end(activity) }

    func play(_ plan: MotionPlan, window: Int?) async {
        await overlay.follow(plan, window: window)
        at = plan.end
    }
}
