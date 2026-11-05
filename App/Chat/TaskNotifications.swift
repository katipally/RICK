import Foundation
import RChat
import RCore
import RHome
import UserNotifications

/// What one notification about a background task says and offers.
struct TaskNotification: Equatable {
    enum Kind: Equatable { case finished, failed, limitReached, question, approval }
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
}

enum TaskNotificationPolicy {
    private static let bodyLimit = 200

    /// Nil when nothing should be posted: notifications are off, the notch is open and already shows the task, or the event is one the person caused (a stop).
    static func decide(_ event: TaskEvent, enabled: Bool, notchOpen: Bool) -> TaskNotification? {
        guard enabled, !notchOpen else { return nil }
        switch event {
        case .ended(let id, let title, let status, let outcome, let summary):
            switch status {
            case .completed: return make(.finished, id, title, String(localized: "Finished. \(clip(summary))"))
            case .failed where outcome == .limitReached: return make(.limitReached, id, title, String(localized: "Stopped at its limit. \(clip(summary))"))
            case .failed: return make(.failed, id, title, String(localized: "Did not finish. \(clip(summary))"))
            case .needsInput: return make(.question, id, title, String(localized: "Needs an answer from you. \(clip(summary))"))
            default: return nil
            }
        case .question(let id, let title, let text): return make(.question, id, title, String(localized: "Asks: \(clip(text))"))
        case .approval(let approvalID, let request, let id, let title):
            var note = make(.approval, id, title, String(localized: "Needs your approval: \(clip(request.headline))"))
            note.approvalID = approvalID
            note.canDecide = mayDecideFromNotification(request)
            return note
        }
    }

    /// A banner is easy to hit by accident and says little, so it never allows what a person should read first:
    /// high-stakes actions and anything marked ask-every-time (destructive shell, sensitive apps) are Open only.
    /// What a banner allows is allow-once; "always allow" is never offered.
    static func mayDecideFromNotification(_ request: ApprovalRequest) -> Bool { !request.risk.isHighStakes && !request.askEveryTime }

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
    }

    private let tasks: BackgroundTasks
    private let approver: Approver
    private let enabled: () -> Bool
    private let notchOpen: () -> Bool
    private let open: (TaskID) -> Void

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
            UNNotificationCategory(identifier: Action.approvalCategory, actions: [open, approve, deny], intentIdentifiers: [])
        ])
        approver.observe { [weak self] change in
            switch change {
            case .requested(let pending): self?.consider(pending)
            case .resolved(let id): UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier(approval: id)])
            }
        }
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
        guard await authorized(center) else { return }
        let content = UNMutableNotificationContent()
        content.title = note.title
        content.body = note.body
        content.sound = .default
        content.threadIdentifier = note.taskID
        content.interruptionLevel = note.isUrgent ? .timeSensitive : .active
        content.categoryIdentifier = note.canDecide ? Action.approvalCategory : asked == nil ? Action.taskCategory : Action.questionCategory
        content.userInfo = ["task": note.taskID, "approval": note.approvalID ?? "", "question": asked.map(BackgroundTasks.digest) ?? ""]
        let id = note.approvalID.map(Self.identifier(approval:)) ?? "task." + note.taskID
        do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) }
        catch { RickLog.error("Could not post a task notification: \(error.localizedDescription)") }
    }

    private func authorized(_ center: UNUserNotificationCenter) async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: true
        case .notDetermined: (try? await center.requestAuthorization(options: [.alert, .sound])) == true
        default: false
        }
    }

    private static func identifier(approval id: String) -> String { "approval." + id }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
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
        default:
            if !task.isEmpty { open(task) }
        }
    }
}
