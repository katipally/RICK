import ActivityKit
import Observation
import RCore
import RHome
import RPhone
import RSync
import UIKit

/// Keeps Rick's one Live Activity, which shows whatever matters most right now and rotates by updating itself: a request waiting on the person, then a voice conversation, then a running Mac task (a phone task, a watch run),
/// then Rick's latest reply, streaming or with the answers it suggested. A second activity is never started; a finished task's outcome stays on the lock screen for a while once nothing else is left.
/// The app updates it from the work snapshot, the open thread and the voice session while it runs, and from a CloudKit push that wakes it. With no push server, nothing updates it while the app is suspended and no push arrives,
/// so it carries a stale date and says so.
@MainActor
enum TaskActivityCenter {
    typealias State = RickTaskAttributes.ContentState

    /// Past this long without an update the system marks the activity out of date and the lock screen asks to open Rick.
    private static let staleAfter: TimeInterval = 600
    /// How long a finished task's outcome stays on the lock screen.
    private static let lingerAfter: TimeInterval = 300
    private static let detailMax = 120
    /// A suggested reply that was never answered stops asking after this long.
    private static let suggestionStale: TimeInterval = 1800
    /// How long Rick's finished reply stays when it suggested no answers. Not measured.
    private static let tailHold: TimeInterval = 8
    /// A reply that streams nothing for this long is dropped, so a turn that ended unseen does not hold the activity. Not measured.
    private static let streamSilence: TimeInterval = 120
    /// The least time between two pushes to the activity, which the system rations. Not measured.
    private static let minInterval = Duration.seconds(1)

    /// What one source wants the activity to show. `expires` is when it stops wanting to.
    private struct Source {
        var state: State
        var since = Date.now
        var expires: Date?
    }

    /// The voice conversation as the session reports it.
    struct Voice: Equatable {
        var phase: RickTaskAttributes.VoicePhase
        var muted: Bool
        var startedAt: Date
        var tail: String
    }

    private static var taskSource: Source?
    private static var voiceSource: Source?
    private static var replySource: Source?
    private static var pending: RickTaskAttributes.Pending?
    /// The work snapshot has been read, so an empty answer means nothing is running rather than not loaded yet.
    private static var workRead = false
    private static var endReply = false
    private static var following = false
    /// Set while a `LiveActivityIntent` runs, which the system lets start an activity with the app in the background.
    private static var inIntent = false
    /// Activities this center ended, so the dismissal that follows is not taken for the person swiping one away.
    private static var ended: Set<String> = []
    /// Chats and tasks whose activity the person swiped away, so a later change does not bring it back.
    private static var dismissed: Set<String> = []

    private static var dirty = false, bypass = false
    private static var loop: Task<Void, Never>?
    private static var sleeper: Task<Void, Never>?
    private static var wake: Task<Void, Never>?
    private static var lastPush: ContinuousClock.Instant?

    /// Whether the streaming reply's words reach the activity at all: only when the app is not in front or an activity is already showing, so a reply read on screen costs the observer nothing per token.
    @MainActor @Observable fileprivate final class TailInterest { var on = false }
    private static let interest = TailInterest()

    private static func refreshInterest() {
        let wanted = UIApplication.shared.applicationState != .active || !Activity<RickTaskAttributes>.activities.isEmpty
        if wanted != interest.on { interest.on = wanted }
    }

    // MARK: sources

    static func follow(_ app: AppModel) {
        guard !following else { return }
        following = true
        refreshInterest()
        let work = app.work, thread = app.thread
        Task {
            for await snapshot in Observations({ work.snapshot }) {
                await apply(snapshot) { await work.steps(of: $0) }
                schedule()
            }
        }
        Task {
            var before: String?
            var running = false
            for await look in Observations({ TurnLook(thread, tail: interest.on) }) {
                guard voiceSource == nil else { running = false; continue }
                if look.running {
                    if !running { before = look.replyID }
                    running = true
                    streaming(chat: look.segment, text: look.replyID == before ? "" : look.text)
                } else if running {
                    running = false
                    held()
                }
            }
        }
    }

    /// One look at the current work, for a push that woke the app: the snapshot the database holds now.
    static func refresh(_ work: any MacWorking) async {
        for await snapshot in work.snapshots() {
            await apply(snapshot) { await work.steps(of: $0, limit: WorkLimits.maxStepsPerTask) }
            await flush()
            return
        }
    }

    /// The voice session's state, or nil once it is over.
    static func voice(_ talk: Voice?) {
        let was = voiceSource
        voiceSource = talk.map {
            Source(state: State(phase: .running, detail: "", stepsDone: 0, stepsTotal: 0, stopping: false, kind: .voice, title: "Rick",
                                voice: $0.phase, muted: $0.muted, startedAt: $0.startedAt, tail: tail($0.tail)))
        }
        guard was?.state != voiceSource?.state else { return }
        schedule(immediately: (was == nil) != (talk == nil))
    }

    /// Shows Rick's last reply in `thread` with the answers it suggested. With none, the reply stays a moment if the activity was already showing it streaming, and is gone otherwise. Started only while the app is in front,
    /// which is the system's rule; from the background it can only update the activity that is already there.
    static func suggest(thread: String, title: String, preview: String, replies: [String]) async {
        let replies = replies.prefix(RickTaskAttributes.maxReplies).map { String($0.prefix(RickTaskAttributes.maxReplyLength)) }
        let showing = replySource?.state.ref == thread
        if replies.isEmpty && !showing {
            replySource = nil
        } else {
            replySource = Source(state: State(phase: replies.isEmpty ? .done : .needsInput, detail: "", stepsDone: 0, stepsTotal: 0, stopping: false, replies: replies.isEmpty ? nil : replies,
                                              kind: .reply, ref: thread, title: String(title.prefix(RickTaskAttributes.maxTitle)), tail: tail(preview)),
                                 expires: .now.addingTimeInterval(replies.isEmpty ? tailHold : suggestionStale))
        }
        await flush()
    }

    /// The person is back in Rick, where the replies show under the answer.
    static func endSuggestions() async {
        replySource = nil
        endReply = true
        await flush()
    }

    /// A suggested answer was sent: the activity waits for the reply to it instead of offering the same answers again.
    static func answered(thread: String) {
        replySource = Source(state: State(phase: .running, detail: "", stepsDone: 0, stepsTotal: 0, stopping: false, kind: .reply, ref: thread, title: replySource?.state.title ?? "Rick"),
                             expires: .now.addingTimeInterval(streamSilence))
    }

    /// The Stop button. Runs in the app process, which the system starts without a screen, so it builds the services itself, as the push handler does.
    static func stop(_ task: String) async {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return }
        do { try await graph.services.work.cancel(task) } catch { RickLog.error("Stop from the lock screen failed: \(error.localizedDescription)"); return }
        await graph.sync.start()
        _ = await graph.sync.flush([SyncKey(.macTask, SyncName.task(task))])
        if taskSource?.state.ref == task { taskSource?.state.stopping = true }
    }

    /// Marks `button` as pressed on the activity at once, runs what it does, and clears the mark when the result has landed.
    static func pressing(_ button: RickTaskAttributes.Pending, _ action: () async -> Void) async {
        pending = button
        await flush()
        await action()
        pending = nil
        await flush()
    }

    /// Runs the render a `LiveActivityIntent` asked for to the end, with the permission to start the activity that the intent carries.
    static func settle() async {
        inIntent = true
        await flush()
        inIntent = false
    }

    /// The app moved between front and back: a reply that streamed while the person watched may now need to show on the lock screen.
    static func sceneChanged() {
        refreshInterest()
        schedule(immediately: true)
    }

    private static func streaming(chat: String?, text: String) {
        replySource = Source(state: State(phase: .running, detail: "", stepsDone: 0, stepsTotal: 0, stopping: false, kind: .reply, ref: chat ?? "", title: "Rick", tail: tail(text)),
                             expires: .now.addingTimeInterval(streamSilence))
        schedule()
    }

    /// The turn ended without suggesting answers, so its last words stay for a moment.
    private static func held() {
        guard var source = replySource, source.state.replies == nil else { return }
        source.state.phase = .done
        source.expires = .now.addingTimeInterval(tailHold)
        replySource = source
        schedule()
    }

    /// The last line or two of `text`, flat, at most `maxTail` characters, cut at a word with an ellipsis in front.
    private static func tail(_ text: String) -> String? {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > RickTaskAttributes.maxTail else { return flat.isEmpty ? nil : flat }
        let cut = flat.suffix(RickTaskAttributes.maxTail - 1)
        return "…" + (cut.firstIndex(of: " ").map { cut[cut.index(after: $0)...] } ?? cut)
    }

    private struct TurnLook: Equatable {
        /// Only the end of the reply is shown, and whitespace is flattened out of it, so this many times the tail's length is read from the end: room for the whitespace, and no pass over a long reply per update.
        static let window = 4
        var running: Bool
        var segment: String?
        var replyID: String?
        var text: String

        /// Reads the reply's words, and so is woken by each token, only with `tail`.
        @MainActor init(_ thread: ThreadModel, tail: Bool) {
            let id = thread.newestReplyID
            running = thread.status.isRunning
            segment = thread.segmentID
            replyID = id
            text = tail && thread.status.isRunning ? thread.rows.last { $0.id == id }.map { String($0.text.suffix(RickTaskAttributes.maxTail * TurnLook.window)) } ?? "" : ""
        }
    }

    // MARK: work

    private static func apply(_ snapshot: MacWorkSnapshot, steps: (String) async -> [MacStepView]) async {
        // Before the first read the snapshot is empty, which must not end an activity a task still owns.
        guard ActivityAuthorizationInfo().areActivitiesEnabled, !(snapshot.tasks.isEmpty && snapshot.approvals.isEmpty) else { return }
        workRead = true
        if let target = pick(snapshot) {
            taskSource = Source(state: await contentState(of: target, snapshot, steps))
        } else if let old = taskSource, !old.state.phase.isFinished, let task = snapshot.tasks.first(where: { $0.id == old.state.ref }), task.state.isTerminal {
            // A finished task keeps its outcome for a while; one that merely gave way to another goes at once.
            taskSource = Source(state: await contentState(of: task, snapshot, steps), expires: .now.addingTimeInterval(lingerAfter))
        } else if taskSource?.state.phase.isFinished != true {
            taskSource = nil
        }
    }

    private static func pick(_ snapshot: MacWorkSnapshot) -> MacTaskView? {
        let asking = Set(snapshot.approvals.filter { $0.state == .pending }.compactMap(\.taskID))
        let live = snapshot.tasks.filter { !$0.state.isTerminal && ($0.origin == "phone" || $0.origin == "watch" || asking.contains($0.id)) }
        return live.first { asking.contains($0.id) } ?? live.first
    }

    /// The step counts follow `MacWorkCard`: finished steps against finished plus planned, and just the count while nothing is planned.
    private static func contentState(of task: MacTaskView, _ snapshot: MacWorkSnapshot, _ steps: (String) async -> [MacStepView]) async -> State {
        let all = task.state == .requested ? [] : await steps(task.id)
        let past = all.filter { $0.kind != .plan }
        let ahead = all.count - past.count
        let asked = snapshot.approvals.first { $0.state == .pending && $0.taskID == task.id }
        let phase: RickTaskAttributes.Phase = if asked != nil {
            .needsApproval
        } else {
            switch task.state {
            case .requested, .claimed: .queued
            case .running: .running
            case .waiting: .waiting
            case .needsApproval: .needsApproval
            case .needsInput: .needsInput
            case .done: .done
            case .failed: .failed
            case .cancelled: .stopped
            }
        }
        let detail = asked.map { "\($0.tool) · \($0.action)" } ?? task.progress
        return State(phase: phase, detail: String(detail.prefix(detailMax)),
                     stepsDone: ahead == 0 ? max(task.stepCount, past.count) : past.filter { $0.status == .ok }.count,
                     stepsTotal: ahead == 0 ? 0 : past.count + ahead, stopping: task.cancelRequested && !task.state.isTerminal,
                     approvalID: asked?.id, approvalInPlace: asked.map { RemoteApprovalPolicy.way(for: $0) == .direct },
                     kind: task.origin == "watch" ? .watch : .task, ref: task.id, title: String(task.title.prefix(RickTaskAttributes.maxTitle)), macName: task.deviceName)
    }

    // MARK: showing

    /// An approval first, since it holds a Mac task up, then voice, then a running task, then whichever of a finished task and Rick's reply is newer.
    private static func choose() -> Source? {
        let now = Date.now
        let task = taskSource.flatMap { $0.expires.map { $0 > now } ?? true ? $0 : nil }
        let reply = replySource.flatMap { $0.expires.map { $0 > now } ?? true ? $0 : nil }
        if let task, task.state.approvalID != nil, !task.state.phase.isFinished { return task }
        if let voiceSource { return voiceSource }
        if let task, !task.state.phase.isFinished { return task }
        return [reply, task].compactMap { $0 }.max { $0.since < $1.since }
    }

    private static func key(_ state: State) -> String { "\(state.kind.rawValue):\(state.ref)" }

    private static func isOutcome(_ state: State) -> Bool { (state.kind == .task || state.kind == .watch) && state.phase.isFinished }

    /// The system's rule: an activity starts with the app in front, or from a `LiveActivityIntent`. One that streams a reply starts only as the person leaves, since they are reading it.
    private static func canStart(_ state: State) -> Bool {
        let app = UIApplication.shared.applicationState
        if state.kind == .reply, state.replies == nil { return app == .inactive }
        return inIntent || app == .active
    }

    private static func relevance(_ state: State) -> Double {
        if state.approvalID != nil { return 100 }
        return switch state.kind {
        case .voice: 75
        case .task, .watch: 50
        case .reply: 40
        }
    }

    /// Pushes what `choose` wants to the one activity: starts it, updates it, rotates it to another source, or ends it. True when it changed what the system holds.
    private static func render() async -> Bool {
        defer {
            refreshInterest()
            rearm()
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        let want = choose()
        let all = Activity<RickTaskAttributes>.activities
        let alive = all.filter { $0.activityState == .active || $0.activityState == .stale }
        let current = alive.first
        for extra in alive.dropFirst() { await end(extra, nil, .immediate) }
        let explicitEnd = endReply
        endReply = false
        guard let want else {
            guard let current else { return false }
            let state = current.content.state
            let orphan = switch state.kind {
            case .voice: true
            case .reply: explicitEnd || (current.content.staleDate ?? .distantPast) < .now
            case .task, .watch: workRead
            }
            guard orphan else { return false }
            await end(current, nil, .immediate)
            return true
        }
        var state = want.state
        state.pending = pending
        if isOutcome(state) {
            guard let current else { return false }
            let final = ActivityContent(state: state, staleDate: nil)
            // An end cannot alert, so the island opens on an update that lands just before it.
            if let alert = await alert(from: current.content.state, to: state) { await current.update(final, alertConfiguration: alert) }
            await end(current, final, .after(want.since.addingTimeInterval(lingerAfter)))
            return true
        }
        let content = ActivityContent(state: state, staleDate: staleDate(of: want), relevanceScore: relevance(state))
        if let current {
            guard current.content.state != state else { return false }
            await current.update(content, alertConfiguration: await alert(from: current.content.state, to: state))
            return true
        }
        guard canStart(state), !dismissed.contains(key(state)) else { return false }
        for old in all where old.activityState == .ended { await old.end(nil, dismissalPolicy: .immediate) }
        do {
            watch(try Activity.request(attributes: RickTaskAttributes(taskID: "rick", title: "Rick", macName: nil, kind: nil), content: content, pushType: nil))
            return true
        } catch {
            RickLog.error("Could not start Rick's Live Activity: \(error.localizedDescription)")
            return false
        }
    }

    /// Opens the island for a moment, like a banner, for the two changes that need the person: a request newly waiting on them, and a task newly done or failed. Nothing else alerts.
    /// A finished or failed task waits for the end of quiet hours and comes as a notification then; a request waiting on the person is urgent and opens the island at once.
    private static func alert(from old: State, to new: State) async -> AlertConfiguration? {
        if let approval = new.approvalID, approval != old.approvalID, !new.phase.isFinished {
            return AlertConfiguration(title: "Rick needs your OK", body: LocalizedStringResource(stringLiteral: new.title), sound: .default)
        }
        guard new.kind == .task || new.kind == .watch, old.phase != new.phase || old.ref != new.ref else { return nil }
        let title: LocalizedStringResource
        switch new.phase {
        case .done: title = "Rick finished"
        case .failed: title = "Rick could not finish"
        default: return nil
        }
        if await ReplyNotifier.shared.hold(title: String(localized: title), body: new.title, id: "rick.held.\(new.ref)") { return nil }
        return AlertConfiguration(title: title, body: LocalizedStringResource(stringLiteral: new.title), sound: .default)
    }

    private static func staleDate(of source: Source) -> Date? {
        switch source.state.kind {
        case .voice: nil
        case .reply: source.expires
        case .task, .watch: .now.addingTimeInterval(staleAfter)
        }
    }

    private static func end(_ activity: Activity<RickTaskAttributes>, _ final: ActivityContent<State>?, _ policy: ActivityUIDismissalPolicy) async {
        ended.insert(activity.id)
        await activity.end(final, dismissalPolicy: policy)
    }

    /// A swiped-away voice activity ends the conversation, which the system requires of a recording that has no activity; any other is not brought back.
    private static func watch(_ activity: Activity<RickTaskAttributes>) {
        Task {
            for await state in activity.activityStateUpdates where state == .dismissed {
                if ended.remove(activity.id) != nil { return }
                let last = activity.content.state
                if last.kind == .voice { await VoiceSession.live?.endAndWait() } else { dismissed.insert(key(last)) }
                return
            }
        }
    }

    // MARK: pacing

    /// Many changes in a second make one push: this marks the inputs dirty and a single loop pushes the latest, at most once per `minInterval` unless `immediately`.
    private static func schedule(immediately: Bool = false) {
        dirty = true
        if immediately {
            bypass = true
            sleeper?.cancel()
        }
        guard loop == nil else { return }
        loop = Task {
            while dirty {
                if !bypass, let last = lastPush {
                    let nap = Task<Void, Never> { _ = try? await Task.sleep(until: last + minInterval) }
                    sleeper = nap
                    await nap.value
                    sleeper = nil
                }
                bypass = false
                dirty = false
                if await render() { lastPush = .now }
            }
            loop = nil
        }
    }

    /// Pushes now and returns once it has landed.
    static func flush() async {
        schedule(immediately: true)
        await loop?.value
    }

    /// Looks again when the next source stops wanting the activity.
    private static func rearm() {
        wake?.cancel()
        guard let next = [taskSource, replySource].compactMap({ $0?.expires }).filter({ $0 > .now }).min() else { return }
        wake = Task {
            try? await Task.sleep(for: .seconds(next.timeIntervalSinceNow + 0.1))
            guard !Task.isCancelled else { return }
            schedule(immediately: true)
        }
    }
}

// Xcode 27's ActivityKit runs update and end off the caller's actor but does not mark Activity Sendable. The system serializes access to an activity.
extension Activity: @unchecked @retroactive Sendable {}
