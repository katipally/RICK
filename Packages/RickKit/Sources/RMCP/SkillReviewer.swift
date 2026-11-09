import Foundation
import RChat
import RHome

/// Picks the finished turns that get a `SkillReview`, for the Notch and for engine tasks alike, so both share one cooldown and one review backend (the Helpers choice, else the route's remote model, else the on-device one).
/// A review runs after the reply is delivered, at background priority, and only for a clean multi-step turn that is not too soon after the last one.
@MainActor
public final class SkillReviewer {
    private let library: SkillLibrary
    private let saved: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var last: ContinuousClock.Instant?
    private var turnsSince = 0

    /// `saved` runs after a review wrote a skill, so the app can list it.
    public init(library: SkillLibrary, saved: @escaping @MainActor () async -> Void) { self.library = library; self.saved = saved }

    /// A review shares the on-device model, so it never runs beside a turn: the caller cancels it when one starts.
    public func cancel() { task?.cancel(); task = nil }

    public func schedule(_ turn: SkillReview.Turn, end: ReplyEnd?, backend: LocalBackend) {
        turnsSince += 1
        let system = ProcessInfo.processInfo
        guard SkillReview.qualifies(steps: turn.steps, end: end), SkillReview.isTypedRequest(turn.request), turnsSince >= 3,
              last.map({ ContinuousClock.now - $0 >= SkillReview.cooldown }) ?? true,
              !system.isLowPowerModeEnabled, system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        last = .now; turnsSince = 0
        var review = SkillReview(model: backend.model, library: library)
        review.replyTokens = max(review.replyTokens, backend.replyFloor)
        task = Task.detached(priority: .background) { [saved] in
            do {
                guard try await review.run(turn) != nil else { return }
                await saved()
            } catch is CancellationError {
            } catch { RickLog.error("Skill review did not save a skill: \(error.localizedDescription)") }
        }
    }
}
