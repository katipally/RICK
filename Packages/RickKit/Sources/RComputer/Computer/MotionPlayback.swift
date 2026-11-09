import CoreGraphics
import Foundation
import os

/// Shows Rick's cursor travelling a planned path. Called for every background pointer action before its click, where the cursor is the only thing that moves.
/// `window` is the window being acted on, which the cursor stacks above.
/// Returns when the cursor is on `plan.end`, or at once when the task is cancelled.
protocol ComputerMotion: Sendable {
    func play(_ plan: MotionPlan, window: Int?) async
}

extension MotionPlan {
    /// The longest an agent-only cursor move may take. The click waits for it, so it is only a cue.
    static let backgroundBudget: TimeInterval = 0.3

    /// The same path, squeezed to `limit` seconds when it is longer. O(samples).
    func capped(at limit: TimeInterval) -> MotionPlan { arrival > limit ? retimed(to: limit) : self }
}

/// Moves the agent cursor along the plan with `place`, each sample at its own time on the wall clock. Works with any `ComputerCursor`, at the cost of a
/// task hop per sample; the overlay's own motion plays by display frames instead.
struct CursorPlacingMotion: ComputerMotion {
    let cursor: any ComputerCursor
    let pause: @Sendable (Duration) async throws -> Void

    func play(_ plan: MotionPlan, window: Int?) async {
        let start = ContinuousClock.now
        for sample in plan.samples {
            let wait = start + .seconds(sample.t) - .now
            if wait > .zero { try? await pause(wait) }
            guard !Task.isCancelled else { return }
            await cursor.place(at: sample.point)
        }
    }
}

/// Where Rick's cursor last was, so the next path starts there. Nil before the first move of a run, which then appears at its target.
final class CursorTrail: Sendable {
    private let last = OSAllocatedUnfairLock<CGPoint?>(initialState: nil)

    var point: CGPoint? {
        get { last.withLock { $0 } }
        set { last.withLock { $0 = newValue } }
    }
}
