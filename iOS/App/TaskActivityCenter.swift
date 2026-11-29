import ActivityKit
import Observation
import RCore
import RHome
import RPhone
import RSync
import UIKit

/// Keeps one Live Activity for the Mac task that matters most: a task this phone started, a routine run, or one waiting on an approval, with a pending approval first. A second kind of activity holds Rick's last
/// reply and the answers it suggested, for the time between leaving the app and coming back.
/// The app updates it from the work snapshot while it runs and from a CloudKit push that wakes it. With no push server, nothing updates it while the app is suspended and no push arrives, so it carries a stale date and says so.
@MainActor
enum TaskActivityCenter {
    /// Past this long without an update the system marks the activity out of date and the lock screen asks to open Rick.
    private static let staleAfter: TimeInterval = 600
    /// How long a finished task's outcome stays on the lock screen.
    private static let lingerAfter: TimeInterval = 300
    private static let detailMax = 120
    /// A suggested reply that was never answered stops asking after this long.
    private static let suggestionStale: TimeInterval = 1800
    /// Tasks whose activity the person swiped away, so a later change does not bring it back.
    private static var dismissed: Set<String> = []

    static func follow(_ work: WorkModel) {
        Task {
            for await snapshot in Observations({ work.snapshot }) {
                await apply(snapshot) { await work.steps(of: $0) }
            }
        }
    }

    /// One look at the current work, for a push that woke the app: the snapshot the database holds now.
    static func refresh(_ work: any MacWorking) async {
        for await snapshot in work.snapshots() {
            await apply(snapshot) { await work.steps(of: $0, limit: WorkLimits.maxStepsPerTask) }
            return
        }
    }

    /// The Stop button. Runs in the app process, which the system starts without a screen, so it builds the services itself, as the push handler does.
    static func stop(_ task: String) async {
        guard let graph = try? await AppEnvironment.shared.resolve() else { return }
        do { try await graph.services.work.cancel(task) } catch { RickLog.error("Stop from the lock screen failed: \(error.localizedDescription)"); return }
        await graph.sync.start()
        _ = await graph.sync.flush([SyncKey(.macTask, SyncName.task(task))])
        for activity in running where activity.attributes.taskID == task {
            var state = activity.content.state
            state.stopping = true
            await activity.update(ActivityContent(state: state, staleDate: activity.content.staleDate, relevanceScore: activity.content.relevanceScore))
        }
    }

    private static var live: [Activity<RickTaskAttributes>] {
        Activity<RickTaskAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
    }

    private static var running: [Activity<RickTaskAttributes>] { live.filter { $0.attributes.kind != .reply } }

    private static var suggestions: [Activity<RickTaskAttributes>] { live.filter { $0.attributes.kind == .reply } }

    /// Shows Rick's last reply in `thread` with the answers it suggested. A reply that suggested none ends the thread's activity. Started only while the app is in front, which is the system's rule;
    /// from the background it can only update the one that is already there.
    static func suggest(thread: String, title: String, preview: String, replies: [String]) async {
        let replies = replies.prefix(RickTaskAttributes.maxReplies).map { String($0.prefix(RickTaskAttributes.maxReplyLength)) }
        let existing = suggestions.first { $0.attributes.taskID == thread }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, !replies.isEmpty else {
            await existing?.end(nil, dismissalPolicy: .immediate)
            return
        }
        let state = RickTaskAttributes.ContentState(phase: .needsInput, detail: String(preview.prefix(detailMax)), stepsDone: 0, stepsTotal: 0, stopping: false, replies: replies)
        let content = ActivityContent(state: state, staleDate: .now.addingTimeInterval(suggestionStale), relevanceScore: 40)
        if let existing {
            await existing.update(content)
        } else if UIApplication.shared.applicationState == .active {
            for other in suggestions { await other.end(nil, dismissalPolicy: .immediate) }
            do { _ = try Activity.request(attributes: RickTaskAttributes(taskID: thread, title: title, macName: nil, kind: .reply), content: content, pushType: nil) } catch { RickLog.error("Could not start the reply's Live Activity: \(error.localizedDescription)") }
        }
    }

    /// The person is back in Rick, where the replies show under the answer.
    static func endSuggestions() async {
        for activity in suggestions { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    private static func apply(_ snapshot: MacWorkSnapshot, steps: (String) async -> [MacStepView]) async {
        // Before the first read the snapshot is empty, which must not end an activity a task still owns.
        guard ActivityAuthorizationInfo().areActivitiesEnabled, !(snapshot.tasks.isEmpty && snapshot.approvals.isEmpty) else { return }
        let target = pick(snapshot)
        let current = running
        for activity in current where activity.attributes.taskID != target?.id { await finish(activity, snapshot, steps) }
        guard let target else { return }
        let latest = await contentState(of: target, snapshot, steps)
        let content = ActivityContent(state: latest, staleDate: .now.addingTimeInterval(staleAfter), relevanceScore: latest.phase == .needsApproval ? 100 : 50)
        if let activity = current.first(where: { $0.attributes.taskID == target.id }) {
            if activity.content.state != latest { await activity.update(content) }
        } else if !dismissed.contains(target.id), UIApplication.shared.applicationState == .active {
            // The system only starts an activity from the foreground.
            let attributes = RickTaskAttributes(taskID: target.id, title: target.title, macName: target.deviceName, kind: target.origin == "routine" ? .routine : .task)
            do { watch(try Activity.request(attributes: attributes, content: content, pushType: nil), task: target.id) } catch { RickLog.error("Could not start the task's Live Activity: \(error.localizedDescription)") }
        }
    }

    private static func pick(_ snapshot: MacWorkSnapshot) -> MacTaskView? {
        let asking = Set(snapshot.approvals.filter { $0.state == .pending }.compactMap(\.taskID))
        let live = snapshot.tasks.filter { !$0.state.isTerminal && ($0.origin == "phone" || $0.origin == "routine" || asking.contains($0.id)) }
        return live.first { asking.contains($0.id) } ?? live.first
    }

    /// A finished task keeps its outcome on the lock screen for a while; one that merely gave way to another goes at once.
    private static func finish(_ activity: Activity<RickTaskAttributes>, _ snapshot: MacWorkSnapshot, _ steps: (String) async -> [MacStepView]) async {
        guard let task = snapshot.tasks.first(where: { $0.id == activity.attributes.taskID }), task.state.isTerminal else {
            await activity.end(nil, dismissalPolicy: .immediate)
            return
        }
        await activity.end(ActivityContent(state: await contentState(of: task, snapshot, steps), staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(lingerAfter)))
    }

    /// The step counts follow `MacWorkCard`: finished steps against finished plus planned, and just the count while nothing is planned.
    private static func contentState(of task: MacTaskView, _ snapshot: MacWorkSnapshot, _ steps: (String) async -> [MacStepView]) async -> RickTaskAttributes.ContentState {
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
        return RickTaskAttributes.ContentState(phase: phase, detail: String(detail.prefix(detailMax)),
                                               stepsDone: ahead == 0 ? max(task.stepCount, past.count) : past.filter { $0.status == .ok }.count,
                                               stepsTotal: ahead == 0 ? 0 : past.count + ahead, stopping: task.cancelRequested && !task.state.isTerminal,
                                               approvalID: asked?.id, approvalInPlace: asked.map { RemoteApprovalPolicy.way(for: $0) == .direct })
    }

    private static func watch(_ activity: Activity<RickTaskAttributes>, task: String) {
        Task {
            for await state in activity.activityStateUpdates where state == .dismissed { dismissed.insert(task) }
        }
    }
}

// Xcode 27's ActivityKit runs update and end off the caller's actor but does not mark Activity Sendable. The system serializes access to an activity.
extension Activity: @unchecked @retroactive Sendable {}
