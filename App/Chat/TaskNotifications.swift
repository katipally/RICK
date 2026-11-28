import Foundation
import RChat
import RCore
import RHome
import RMeetings
import RPhone
import RStore
import UserNotifications

/// What one notification about a background task says and offers.
struct TaskNotification: Equatable {
    enum Kind: Equatable { case finished, failed, limitReached, question, approval, paused }
    var kind: Kind
    var taskID: TaskID
    var title: String
    var body: String
    var approvalID: String?
    /// Approve and Deny sit on the banner. Only a low-risk approval that may be remembered gets them.
    var canDecide = false
    /// A question can be answered from the banner. An approval never can: it has Approve and Deny, judged on their own.
    var canReply: Bool { kind == .question }
    /// Only an approval breaks through a Focus.
    var isUrgent: Bool { kind == .approval }
}

enum TaskEvent: Equatable {
    case ended(taskID: TaskID, title: String, status: TaskStatus, outcome: TaskOutcome?, summary: String)
    case question(taskID: TaskID, title: String, text: String)
    case approval(id: String, request: ApprovalRequest, taskID: TaskID, title: String)
    case paused(taskID: TaskID, title: String)
}

enum TaskNotificationPolicy {
    private static let bodyLimit = 200

    /// Nil when nothing should be posted: notifications are off, the notch is open and already shows the task, or the event is one the person caused (a stop).
    static func decide(_ event: TaskEvent, enabled: Bool, notchOpen: Bool) -> TaskNotification? {
        guard enabled, !notchOpen else { return nil }
        switch event {
        case .ended(let id, let title, let status, let outcome, let summary):
            if summary.hasPrefix(BlockedRun.lead) { return make(.failed, id, title, clip(summary)) }
            switch status {
            case .completed: return make(.finished, id, title, String(localized: "Finished. \(clip(summary))"))
            case .failed where outcome == .limitReached: return make(.limitReached, id, title, String(localized: "Stopped at its limit. \(clip(summary))"))
            case .failed: return make(.failed, id, title, String(localized: "Did not finish. \(clip(summary))"))
            case .needsInput: return make(.question, id, title, String(localized: "Needs an answer from you. \(clip(summary))"))
            default: return nil
            }
        case .question(let id, let title, let text): return make(.question, id, title, String(localized: "Asks: \(clip(text))"))
        case .approval(let approvalID, let request, let id, let title):
            let shown = String(localized: "Needs your approval: \(clip(request.headline))")
            var note = make(.approval, id, title, fitsBanner(request) ? shown : shown + " " + String(localized: "Open to review the full command."))
            note.approvalID = approvalID
            note.canDecide = mayDecideFromNotification(request)
            return note
        case .paused(let id, let title): return make(.paused, id, title, String(localized: "Paused because you used the mouse or keyboard. Hand back?"))
        }
    }

    /// A banner is easy to hit by accident and says little, so it follows the phone's rule (`RemoteApprovalPolicy`): only a low-risk, one-line request within the banner's length gets Approve,
    /// and high-stakes actions, anything marked ask-every-time (destructive shell, sensitive apps) and anything the hardline refuses are Open only. What a banner allows is allow-once.
    static func mayDecideFromNotification(_ request: ApprovalRequest) -> Bool {
        RemoteApprovalPolicy.way(tool: request.tool, summary: request.summary, truncated: false, risk: request.badge, askEveryTime: request.askEveryTime) == .direct
    }

    private static func fitsBanner(_ request: ApprovalRequest) -> Bool { request.detail.isEmpty && request.headline.count <= bodyLimit }

    private static func make(_ kind: TaskNotification.Kind, _ id: TaskID, _ title: String, _ body: String) -> TaskNotification {
        TaskNotification(kind: kind, taskID: id, title: title.isEmpty ? "Rick" : title, body: Redaction.redact(body).trimmingCharacters(in: .whitespaces))
    }

    private static func clip(_ text: String) -> String {
        String((text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).prefix(bodyLimit))
    }
}

extension Surface {
    static let notification = Surface(rawValue: "notification")
}

/// Posts background task notifications and carries a tap or an Approve/Deny on one back to the app.
@MainActor
final class TaskNotifier: NSObject, UNUserNotificationCenterDelegate {
    private enum Action {
        static let open = "task.open", approve = "task.approve", deny = "task.deny", reply = "task.reply"
        static let taskCategory = "task", approvalCategory = "task.approval", questionCategory = "task.question"
        static let record = "meeting.record", notNow = "meeting.notnow", meetingCategory = "meeting"
        static let handBack = "task.handback", pausedCategory = "task.paused"
        static let suggestionYes = "suggestion.yes", suggestionNotNow = "suggestion.notnow", suggestionCategory = "suggestion"
    }

    /// What a person did with a suggestion's notification.
    enum SuggestionResponse { case yes, notNow, open }

    private let tasks: BackgroundTasks
    private let approver: Approver
    private let enabled: () -> Bool
    private let notchOpen: () -> Bool
    private let open: (TaskID) -> Void
    /// Tasks held by the person's own hands that already got a banner, so one pause says it once.
    private var handHeld: Set<TaskID> = []
    /// Set by the app: the person pressed Hand back on a paused task's notification. An iPhone that holds control gives it up first, so the task does not drive beside it.
    var onHandBack: (TaskID) -> Void = { TaskControl.shared.release($0) }
    /// Set by the app: the person answered a meeting offer from its notification. True is Record.
    var onMeetingAnswer: ((UUID, Bool) -> Void)?
    /// Set by the app: the person tapped a reminder's notification.
    var onReminder: (() -> Void)?
    /// Set by the app: the person answered a suggestion's notification.
    var onSuggestionResponse: ((String, SuggestionResponse) -> Void)?

    init(tasks: BackgroundTasks, approver: Approver, enabled: @escaping () -> Bool, notchOpen: @escaping () -> Bool, open: @escaping (TaskID) -> Void) {
        self.tasks = tasks; self.approver = approver; self.enabled = enabled; self.notchOpen = notchOpen; self.open = open
        super.init()
    }

    /// Takes over the center's delegate and actions. Asks for no permission: that waits for the first notification.
    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let open = UNNotificationAction(identifier: Action.open, title: String(localized: "Open"), options: [.foreground])
        let approve = UNNotificationAction(identifier: Action.approve, title: String(localized: "Approve"), options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: Action.deny, title: String(localized: "Deny"), options: [.destructive])
        let reply = UNTextInputNotificationAction(identifier: Action.reply, title: String(localized: "Reply"), options: [.authenticationRequired],
                                                  textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Your answer"))
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Action.taskCategory, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.questionCategory, actions: [open, reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.approvalCategory, actions: [open, approve, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.pausedCategory, actions: [open, UNNotificationAction(identifier: Action.handBack, title: String(localized: "Hand back"), options: [.authenticationRequired])], intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.meetingCategory, actions: [
                UNNotificationAction(identifier: Action.record, title: String(localized: "Record"), options: [.authenticationRequired]),
                UNNotificationAction(identifier: Action.notNow, title: String(localized: "Not now"), options: [])
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.suggestionCategory, actions: [
                UNNotificationAction(identifier: Action.suggestionYes, title: String(localized: "Yes"), options: [.authenticationRequired]),
                UNNotificationAction(identifier: Action.suggestionNotNow, title: String(localized: "Not now"), options: [])
            ], intentIdentifiers: [])
        ])
        approver.observe { [weak self] change in
            switch change {
            case .requested(let pending): self?.consider(pending)
            case .resolved(let id): UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier(approval: id)])
            }
        }
        TaskControl.shared.observe { [weak self] in Task { @MainActor in self?.holdsChanged() } }
    }

    private func holdsChanged() {
        let held = Set(tasks.items.map(\.id).filter { TaskControl.shared.hold(for: $0)?.reason == .hand })
        for item in tasks.items where held.contains(item.id) && !handHeld.contains(item.id) { deliver(.paused(taskID: item.id, title: item.title)) }
        let lifted = handHeld.subtracting(held).map(Self.identifier(pause:))
        if !lifted.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: lifted) }
        handHeld = held
    }

    /// Asks for permission when the first background task begins, while the person is still looking, so a later decision or finish can reach them.
    func requestAccess() {
        guard enabled() else { return }
        Task { _ = await authorized(UNUserNotificationCenter.current()) }
    }

    func consider(_ notice: BackgroundNotice) {
        let item = tasks.items.first { $0.id == notice.taskID }
        switch notice.kind {
        case .finished(let ok, let summary):
            deliver(.ended(taskID: notice.taskID, title: notice.title, status: item?.status ?? (ok ? .completed : .failed), outcome: item?.outcome, summary: summary))
        case .question(let text, _): deliver(.question(taskID: notice.taskID, title: notice.title, text: text))
        case .progress: break
        }
    }

    private func consider(_ pending: PendingApproval) {
        guard let id = pending.request.parentTaskID ?? pending.request.taskID, let item = tasks.items.first(where: { $0.id == id }) else { return }
        deliver(.approval(id: pending.id, request: pending.request, taskID: id, title: item.title))
    }

    private func deliver(_ event: TaskEvent) {
        guard let note = TaskNotificationPolicy.decide(event, enabled: enabled(), notchOpen: notchOpen()) else { return }
        let asked = note.canReply ? tasks.items.first { $0.id == note.taskID }?.question : nil
        Task { await post(note, asked: asked) }
    }

    /// `asked` is the question a Reply answers; only its digest rides along. Without one the banner offers Open only.
    private func post(_ note: TaskNotification, asked: String?) async {
        let center = UNUserNotificationCenter.current()
        guard await authorized(center), stillPending(note) else { return }
        let content = UNMutableNotificationContent()
        content.title = note.title
        content.body = note.body
        content.sound = .default
        content.threadIdentifier = note.taskID
        content.interruptionLevel = note.isUrgent ? .timeSensitive : .active
        content.categoryIdentifier = note.kind == .paused ? Action.pausedCategory : note.canDecide ? Action.approvalCategory : asked == nil ? Action.taskCategory : Action.questionCategory
        content.userInfo = ["task": note.taskID, "approval": note.approvalID ?? "", "question": asked.map(BackgroundTasks.digest) ?? ""]
        let id = note.approvalID.map(Self.identifier(approval:)) ?? (note.kind == .paused ? Self.identifier(pause: note.taskID) : "task." + note.taskID)
        do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) }
        catch { RickLog.error("Could not post a task notification: \(error.localizedDescription)") }
        if !stillPending(note) { center.removeDeliveredNotifications(withIdentifiers: [id]) }
    }

    /// An approval answered, or a hold lifted, while the banner was being posted must not leave a stale banner behind.
    private func stillPending(_ note: TaskNotification) -> Bool {
        if let approval = note.approvalID { return approver.pending.contains { $0.id == approval } }
        return note.kind != .paused || handHeld.contains(note.taskID)
    }

    /// Offers to record a call as a notification, for when no notch is out to show the pill. The offer asks again every time, and answering or withdrawing it takes the banner down.
    func offer(_ prompt: MeetingPrompt) {
        Task {
            let center = UNUserNotificationCenter.current()
            guard await authorized(center) else {
                RickLog.info("A meeting offer has no notification: notifications are off for Rick")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Record “\(prompt.title)”?")
            content.body = String(localized: "Rick found a call in \(prompt.appName). It records only if you say yes.")
            content.sound = .default
            content.categoryIdentifier = Action.meetingCategory
            content.userInfo = ["meeting": prompt.id.uuidString]
            do { try await center.add(UNNotificationRequest(identifier: Self.identifier(meeting: prompt.id), content: content, trigger: nil)) }
            catch { RickLog.error("Could not post a meeting offer: \(error.localizedDescription)") }
        }
    }

    /// Posts a banner for reminders that came due. A reminder the person cannot be told of (notifications are off) stays in Routines as due.
    func remind(_ due: [Routine], at now: Date) async {
        let center = UNUserNotificationCenter.current()
        guard await authorized(center) else {
            RickLog.info("\(due.count) reminders came due with no notification: notifications are off for Rick")
            return
        }
        for notice in ReminderNotices.make(due, at: now) {
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            content.threadIdentifier = "reminders"
            content.categoryIdentifier = Action.taskCategory
            content.userInfo = ["reminder": notice.reminderID ?? ""]
            do { try await center.add(UNNotificationRequest(identifier: "reminder." + (notice.reminderID ?? UUID().uuidString), content: content, trigger: nil)) }
            catch { RickLog.error("Could not post a reminder notification: \(error.localizedDescription)") }
        }
    }

    func withdraw(_ prompt: UUID) {
        let center = UNUserNotificationCenter.current(), id = Self.identifier(meeting: prompt)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// Posts a suggestion the engine chose to notify about. It never asks for permission: without it the pill is all there is.
    /// A banner has room for two buttons, so Yes (the suggestion's primary action) and Not now; Never for this stays on the card.
    func offer(_ suggestion: Suggestion) {
        Task {
            let center = UNUserNotificationCenter.current()
            switch await center.notificationSettings().authorizationStatus {
            case .authorized, .provisional: break
            default: return
            }
            let content = UNMutableNotificationContent()
            content.title = Redaction.redact(suggestion.title)
            content.body = Redaction.redact(String((suggestion.detail ?? "").prefix(200)))
            content.sound = .default
            content.interruptionLevel = suggestion.urgency == .urgent ? .timeSensitive : .active
            if suggestion.primary != nil { content.categoryIdentifier = Action.suggestionCategory }
            content.userInfo = ["suggestion": suggestion.id]
            do { try await center.add(UNNotificationRequest(identifier: Self.identifier(suggestion: suggestion.id), content: content, trigger: nil)) }
            catch { RickLog.error("Could not post a suggestion: \(error.localizedDescription)") }
        }
    }

    func withdraw(suggestion id: String) {
        let center = UNUserNotificationCenter.current(), request = Self.identifier(suggestion: id)
        center.removeDeliveredNotifications(withIdentifiers: [request])
        center.removePendingNotificationRequests(withIdentifiers: [request])
    }

    private func authorized(_ center: UNUserNotificationCenter) async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: true
        case .notDetermined: (try? await center.requestAuthorization(options: [.alert, .sound])) == true
        default: false
        }
    }

    private static func identifier(approval id: String) -> String { "approval." + id }
    private static func identifier(pause id: TaskID) -> String { "pause." + id }
    private static func identifier(meeting id: UUID) -> String { "meeting." + id.uuidString }
    private static func identifier(suggestion id: String) -> String { "suggestion." + id }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        if let offer = (info["meeting"] as? String).flatMap(UUID.init(uuidString:)) {
            let action = response.actionIdentifier
            await MainActor.run { if action == Action.record || action == Action.notNow { self.onMeetingAnswer?(offer, action == Action.record) } }
            return
        }
        if let id = info["suggestion"] as? String {
            let action = response.actionIdentifier
            let answer: SuggestionResponse? = switch action {
            case Action.suggestionYes: .yes
            case Action.suggestionNotNow: .notNow
            case UNNotificationDefaultActionIdentifier: .open
            default: nil
            }
            if let answer { await MainActor.run { self.onSuggestionResponse?(id, answer) } }
            return
        }
        if info["reminder"] != nil {
            await MainActor.run { self.onReminder?() }
            return
        }
        let task = info["task"] as? String ?? "", approval = info["approval"] as? String ?? "", asked = info["question"] as? String ?? ""
        let text = (response as? UNTextInputNotificationResponse)?.userText ?? ""
        await self.respond(response.actionIdentifier, task: task, approval: approval, asked: asked, text: text)
    }

    /// The approval is looked up and judged again here, so a stale or forged response cannot allow what the banner never offered.
    /// `asked` is the digest of the question the banner carried. A reply goes to the task only while it still waits on that question, and falls back to Open otherwise.
    func respond(_ action: String, task: TaskID, approval: String, asked: String = "", text: String = "") {
        switch action {
        case Action.approve:
            guard let pending = approver.pending.first(where: { $0.id == approval }), TaskNotificationPolicy.mayDecideFromNotification(pending.request) else { open(task); return }
            approver.answer(approval, .allowOnce, by: .notification)
        case Action.deny:
            approver.answer(approval, .deny, by: .notification)
        case Action.reply:
            if !tasks.answer(task, to: asked, text: text) { open(task) }
        case Action.handBack:
            if !task.isEmpty { onHandBack(task) }
        default:
            if !task.isEmpty { open(task) }
        }
    }
}
