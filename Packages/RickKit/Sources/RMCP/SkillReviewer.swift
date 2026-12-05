import Foundation
import RChat
import RHome

/// Picks the finished turns that get a `SkillReview`, for the Notch and for engine tasks alike, so both share one cooldown and one review backend: the selected model, and none when it is not set.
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
    /// The newest run of each recent conversation, so a correction that opens the next turn can look back at it.
    private var endings: [(conversation: String, ending: TurnEnding, plan: PlanState)] = []
    private var pendingCorrection: (conversation: String, words: String)?
    private var retroTask: Task<Void, Never>?
    private var lastRetro: ContinuousClock.Instant?
    private var retroTaskIDs: [TaskID] = []
    /// Set by `stop` until the next turn starts; `stops` counts them, so a billed job started before one knows to discard its answer.
    private var stopped = false
    private var stops = 0
    private static let endingsKept = 8, taskIDsKept = 64

    /// `saved` runs after a review wrote a skill, so the app can list it.
    public init(library: SkillLibrary, saved: @escaping @MainActor () async -> Void) { self.library = library; self.saved = saved }

    /// A review shares the on-device model, so it never runs beside a turn: the caller cancels it when one starts.
    /// One on a billed model is not held, so it runs on: its call may already be paid for, and `SideModel.spent` counts it only when the answer comes back.
    /// Called when a turn starts, it also ends a `stop`.
    public func cancel() { task?.cancel(); task = nil; retroTask?.cancel(); retroTask = nil; stopped = false }

    /// Stop Everything: cancels what runs on device and starts nothing until the next turn. A billed job already asked finishes so its spend counts, then discards its answer.
    public func stop() { cancel(); stopped = true; stops += 1 }

    /// Whether `stop` ran since a job started at `generation`. A reviewer that is gone counts as stopped.
    private func discarded(since generation: Int) -> @Sendable () async -> Bool { { [weak self] in await self?.stops != generation } }

    /// `corrected`: the turn opened by correcting Rick's last reply, see `SkillReview.isCorrection`.
    public func schedule(_ turn: SkillReview.Turn, end: ReplyEnd?, backend: LocalBackend, corrected: Bool) {
        turnsSince += 1
        let read = SkillReview.skillRead(in: turn.steps)
        defer { lastRead = read }
        // A correction that read no skill is about the one the turn before read.
        let patching = (turn.steps.contains { $0.status == .failed } || corrected) ? read ?? (corrected ? lastRead : nil) : nil
        let system = ProcessInfo.processInfo
        let hardFailed = if case .failed? = end { true } else { false }
        guard !stopped, end == .complete || (hardFailed && patching != nil), SkillReview.isTypedRequest(turn.request), patching != nil || (SkillReview.qualifies(steps: turn.steps, end: end) && turnsSince >= 3),
              last.map({ ContinuousClock.now - $0 >= SkillReview.cooldown }) ?? true,
              !system.isLowPowerModeEnabled, !system.onLowBattery, system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        last = .now
        if patching == nil { turnsSince = 0 }
        var review = SkillReview(model: backend.model, library: library)
        review.replyTokens = max(review.replyTokens, backend.replyFloor)
        review.metered = backend.metered
        let discarded = self.discarded(since: stops)
        let job = Task.detached(priority: .background) { [saved, review] in
            do {
                guard try await review.run(turn, patching: patching, discarded: discarded) != nil else { return }
                await saved()
            } catch is CancellationError {
            } catch { RickLog.error("Skill review did not save a skill: \(error.localizedDescription)") }
        }
        task = backend.metered ? nil : job
    }

    /// The person opened a turn in `conversation` with a correction, in their own words. The end of that turn looks back at the run before it.
    public func noteCorrection(_ words: String, in conversation: String) {
        pendingCorrection = SkillReview.isTypedRequest(words) ? (conversation, words) : nil
    }

    /// Looks back once at a run that went wrong, or at the run a correction is about, see `Retrospective`, at most once per task and per `Retrospective.cooldown`.
    /// A run that read a learned skill, from a request the person typed or a watch's stored instructions, patches that skill through `SkillReview` instead, sharing the review's cooldown. A task's brief is the model's, so a task never patches.
    /// The attempt counts only once the model is admitted: a budget or offline refusal leaves the cooldown and the task's one look back unspent.
    /// With neither a correction nor a request there are no words a rule could rest on, so the model is not asked.
    public func retrospect(_ ending: TurnEnding, plan: PlanState, lessons: MemoryStore) async {
        var target: (ending: TurnEnding, plan: PlanState, correction: String?)?
        if let conversation = ending.conversation {
            if let pending = pendingCorrection, pending.conversation == conversation {
                pendingCorrection = nil
                if let previous = endings.last(where: { $0.conversation == conversation }), Retrospective.isRun(previous.ending) { target = (previous.ending, previous.plan, pending.words) }
            }
            endings.removeAll { $0.conversation == conversation }
            endings.append((conversation, ending, plan))
            if endings.count > Self.endingsKept { endings.removeFirst() }
        }
        if target == nil, Retrospective.qualifies(ending) { target = (ending, plan, nil) }
        guard let target, (target.correction ?? target.ending.request) != nil, let backend = try? await SideModel.admit() else { return }
        // Checked after the wait, so a look back that started meanwhile holds the cooldown.
        let system = ProcessInfo.processInfo
        guard !stopped, lastRetro.map({ ContinuousClock.now - $0 >= Retrospective.cooldown }) ?? true, !(target.ending.taskID.map({ retroTaskIDs.contains($0) }) ?? false),
              !system.isLowPowerModeEnabled, !system.onLowBattery, system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        lastRetro = .now
        if let id = target.ending.taskID {
            retroTaskIDs.append(id)
            if retroTaskIDs.count > Self.taskIDsKept { retroTaskIDs.removeFirst() }
        }
        let read = SkillReview.skillRead(in: target.ending.steps), request = target.ending.request
        let patches = read != nil && target.ending.source != .task && request.map(SkillReview.isTypedRequest) == true && (last.map { ContinuousClock.now - $0 >= SkillReview.cooldown } ?? true)
        if patches { last = .now }
        let discarded = self.discarded(since: stops)
        let job = Task.detached(priority: .background) { [library, saved] in
            do {
                if patches, let read, let request, await library.isLearned(read) {
                    var review = SkillReview(model: backend.model, library: library)
                    review.replyTokens = max(review.replyTokens, backend.replyFloor)
                    review.metered = backend.metered
                    let turn = SkillReview.Turn(request: request, steps: target.ending.steps, reply: target.ending.reply, end: target.ending.end)
                    if try await review.run(turn, patching: read, discarded: discarded) != nil { await saved() }
                    return
                }
                _ = try await Retrospective.run(target.ending, plan: target.plan, correction: target.correction, backend: backend, lessons: lessons, discarded: discarded)
            } catch is CancellationError {
            } catch {
                if ErrorClassifier.classify(error) != .offline { RickLog.error("Looking back at a run saved no lesson: \(error.localizedDescription)") }
            }
        }
        retroTask = backend.metered ? nil : job
    }
}
