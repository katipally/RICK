import Foundation

extension MotionPlan {
    /// The longest the real pointer takes to get to a target: Rick holds the user's mouse for the trip, so speed beats a person's pace. Unmeasured.
    static let pointerBudget: TimeInterval = 0.25

    /// The same path, squeezed to `limit` seconds when it is longer. O(samples).
    func capped(at limit: TimeInterval) -> MotionPlan { arrival > limit ? retimed(to: limit) : self }
}
