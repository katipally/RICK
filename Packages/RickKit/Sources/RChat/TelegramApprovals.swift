import Foundation
import RCore
import RTelegram

/// Puts each approval on the phone and takes the answer through the same approver as the notch, the voice and the command line.
/// One prompt is outstanding at a time. The first answer wins, so a late tap is stale. A phone only ever allows once, and a summary that does not fit whole can only be denied here.
@MainActor
public final class TelegramApprovals {
    /// Telegram messages hold 4096 characters; the rest is the prompt's own words.
    public static let summaryLimit = 3500
    private struct Shown { let approval: String, short: String, message: Int?, full: Bool }

    private let approver: Approver
    private let send: @Sendable (String, [ChatButton]) async -> Int?
    private let edit: @Sendable (Int, String) async -> Void
    private let owner: @MainActor (ApprovalRequest) -> Bool
    private var queue: [PendingApproval] = []
    private var current: Shown?
    private var outcome: String?
    private var counter = 0

    /// `owner` says whether a request belongs on the phone: it came from a phone turn, or from a task while the person is away.
    public init(approver: Approver, owner: @escaping @MainActor (ApprovalRequest) -> Bool, send: @escaping @Sendable (String, [ChatButton]) async -> Int?, edit: @escaping @Sendable (Int, String) async -> Void) {
        self.approver = approver; self.owner = owner; self.send = send; self.edit = edit
    }

    public func start() { approver.observe { [weak self] in self?.change($0) } }

    /// The approval a typed yes or no would go to, or nil when nothing waits on the phone.
    public var waitingID: String? { current?.approval }

    /// A button press. Returns the line to flash on the phone, or nil when it settled the approval.
    public func pressed(_ data: String) -> String? {
        let parts = data.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "a", let shown = current, shown.short == parts[1], parts[2] == "y" || parts[2] == "n" else { return "Already answered." }
        return answer(allow: parts[2] == "y", shown)
    }

    /// A typed answer. False when it is not a clear yes or no for the prompt waiting, so the text goes on as a message.
    public func heard(_ text: String) -> Bool {
        guard let shown = current else { return false }
        switch SpokenAnswer(heard: text) {
        case .confirm: return answer(allow: true, shown) == nil
        case .deny: return answer(allow: false, shown) == nil
        case .unclear: return false
        }
    }

    private func answer(allow: Bool, _ shown: Shown) -> String? {
        if allow, !shown.full { return "Too long to show here. Check your Mac." }
        outcome = allow ? "Allowed" : "Denied"
        switch approver.answer(shown.approval, allow ? .allowOnce : .deny, by: .telegram) {
        case .staleApproval: return "Already answered."
        case .accepted: return nil
        }
    }

    private func change(_ change: Approver.Change) {
        switch change {
        case .requested(let pending):
            guard owner(pending.request) else { return }
            queue.append(pending)
            next()
        case .resolved(let id):
            queue.removeAll { $0.id == id }
            guard let shown = current, shown.approval == id else { return }
            current = nil
            let line = outcome ?? "Answered on your Mac"
            outcome = nil
            if let message = shown.message { let edit = edit; Task { await edit(message, line) } }
            next()
        }
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        let pending = queue.removeFirst()
        counter += 1
        let text = Redaction.redact(pending.request.summary)
        let full = text.count <= Self.summaryLimit
        let short = String(counter)
        let shown = Shown(approval: pending.id, short: short, message: nil, full: full)
        current = shown
        let body = (full ? text : String(text.prefix(Self.summaryLimit)) + "\n\nToo long to show whole. You can only deny it here.")
        let buttons = (full ? [ChatButton(label: "Allow", data: "a:\(short):y")] : []) + [ChatButton(label: "Deny", data: "a:\(short):n")]
        Task { [send] in
            let id = await send(body, buttons)
            guard let id else { return }
            if let live = current, live.approval == shown.approval { current = Shown(approval: live.approval, short: live.short, message: id, full: live.full) }
            else { await edit(id, "Answered on your Mac") }
        }
    }
}
