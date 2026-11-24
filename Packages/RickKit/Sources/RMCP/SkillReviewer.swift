import Foundation
import RChat
import RHome

/// Picks the finished turns that get a `SkillReview`, for the Notch and for engine tasks alike, so both share one cooldown and one review backend (the Helpers choice, else the route's remote model, else the on-device one).
/// A review runs after the reply is delivered, at background priority, and only for a clean multi-step turn that is not too soon after the last one.
/// A turn that read a skill and then had a failed step, or that the person corrected, is offered as a patch of that skill instead and needs no clean steps.
@MainActor
public final class SkillReviewer {
    private let library: SkillLibrary
    private let saved: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var last: ContinuousClock.Instant?
    private var turnsSince = 0
    private var lastRead: String?

    /// `saved` runs after a review wrote a skill, so the app can list it.
    public init(library: SkillLibrary, saved: @escaping @MainActor () async -> Void) { self.library = library; self.saved = saved }

    /// A review shares the on-device model, so it never runs beside a turn: the caller cancels it when one starts.
    public func cancel() { task?.cancel(); task = nil }

    public func schedule(_ turn: SkillReview.Turn, end: ReplyEnd?, backend: LocalBackend) {
        turnsSince += 1
        let read = SkillReview.skillRead(in: turn.steps), corrected = SkillReview.isCorrection(turn.request)
        defer { lastRead = read }
        // A correction that read no skill is about the one the turn before read.
        let patching = (turn.steps.contains { $0.status == .failed } || corrected) ? read ?? (corrected ? lastRead : nil) : nil
        let system = ProcessInfo.processInfo
        let hardFailed = if case .failed? = end { true } else { false }
        guard end == .complete || (hardFailed && patching != nil), SkillReview.isTypedRequest(turn.request), patching != nil || (SkillReview.qualifies(steps: turn.steps, end: end) && turnsSince >= 3),
              last.map({ ContinuousClock.now - $0 >= SkillReview.cooldown }) ?? true,
              !system.isLowPowerModeEnabled, !system.onLowBattery, system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        last = .now
        if patching == nil { turnsSince = 0 }
        var review = SkillReview(model: backend.model, library: library)
        review.replyTokens = max(review.replyTokens, backend.replyFloor)
        task = Task.detached(priority: .background) { [saved, review] in
            do {
                guard try await review.run(turn, patching: patching) != nil else { return }
                await saved()
            } catch is CancellationError {
            } catch { RickLog.error("Skill review did not save a skill: \(error.localizedDescription)") }
        }
    }
}
