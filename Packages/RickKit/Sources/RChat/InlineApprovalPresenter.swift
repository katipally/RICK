import Foundation
import Observation

extension ApprovalRequest {
    /// The first line says what will happen; `detail` is the exact text to review.
    public var headline: String { String(summary.prefix { !$0.isNewline }) }
    public var detail: String { String(summary.drop { !$0.isNewline }).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// A short form from outside Rick, such as an MCP server asking for a value. `source` names who is asking, and is never part of what the model reads.
public struct FormPrompt: Sendable, Equatable {
    public struct Choice: Sendable, Equatable { public let value: String; public let title: String
        public init(value: String, title: String) { self.value = value; self.title = title } }
    public struct Field: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable { case text, number, toggle, choice([Choice]) }
        public let id: String
        public let title: String
        public let detail: String
        public let required: Bool
        public let kind: Kind
        /// Text a text or number field starts with, "true" or "false" for a toggle, or the value a choice starts on.
        public let initial: String
        public init(id: String, title: String, detail: String = "", required: Bool, kind: Kind, initial: String = "") {
            self.id = id; self.title = title; self.detail = detail; self.required = required; self.kind = kind; self.initial = initial
        }
    }
    public let source: String
    public let message: String
    public let fields: [Field]
    public init(source: String, message: String, fields: [Field]) { self.source = source; self.message = message; self.fields = fields }
}

public enum FormReply: Sendable, Equatable { case submit([String: String]), decline, cancel }

/// Holds approval requests for the notch to show one at a time, oldest first.
/// Every request is answered exactly once: by `decide`, by cancelling the asking task,
/// or by `cancelAll`.
@MainActor @Observable
public final class InlineApprovalPresenter: ApprovalPresenter {
    public struct Pending: Identifiable, Equatable {
        public let id: UUID
        public let request: ApprovalRequest
        /// Set when the card is a form for the person to fill instead of an action to allow.
        public let form: FormPrompt?
    }

    public private(set) var queue: [Pending] = []
    /// False while a high-stakes request is new or any request has just replaced an answered one, so a stray double-click cannot allow it.
    public private(set) var isArmed = true
    public var current: Pending? { queue.first }

    private let armingDelay: Duration
    private let advanceDelay: Duration
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<ApprovalDecision, Never>] = [:]
    @ObservationIgnored private var checks: [UUID: @Sendable ([String: String]) -> String?] = [:]
    @ObservationIgnored private var replies: [UUID: FormReply] = [:]
    @ObservationIgnored private var arming: Task<Void, Never>?
    @ObservationIgnored private var answeredAt: ContinuousClock.Instant?
    /// Called when a request joins the queue, for a cue that something needs the person.
    @ObservationIgnored public var onArrival: (() -> Void)?

    public init(armingDelay: Duration = Risk.armingDelay, advanceDelay: Duration = .milliseconds(350), now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.armingDelay = armingDelay
        self.advanceDelay = advanceDelay
        self.now = now
    }

    public func present(_ request: ApprovalRequest) async -> ApprovalDecision { await enqueue(request, form: nil, id: UUID()) }

    /// Puts a form on the card queue and waits for the person. A form needs no arming delay, since nothing runs until they submit values they typed.
    public func ask(_ form: FormPrompt, check: @escaping @Sendable ([String: String]) -> String?) async -> FormReply {
        let id = UUID()
        checks[id] = check
        defer { checks[id] = nil }
        _ = await enqueue(ApprovalRequest(tool: "mcp", action: "answer", summary: form.message, risk: .read, askEveryTime: true), form: form, id: id)
        if let reply = replies.removeValue(forKey: id) { return reply }
        return Task.isCancelled ? .cancel : .decline
    }

    /// Sends the values of the form on screen. Returns what is wrong with them, and leaves the form open, or nil once it is answered.
    @discardableResult
    public func submit(_ values: [String: String], for id: UUID) -> String? {
        guard let head = queue.first, head.id == id, head.form != nil else { return nil }
        if let problem = checks[id]?(values) { return problem }
        replies[id] = .submit(values); resolve(id, .allowOnce)
        return nil
    }

    /// Dismisses the form on screen without choosing, as closing a dialog would. Decline is `decide(.deny)`.
    public func cancelForm(for id: UUID) {
        guard queue.first?.id == id, queue[0].form != nil else { return }
        replies[id] = .cancel; resolve(id, .deny)
    }

    private func enqueue(_ request: ApprovalRequest, form: FormPrompt?, id: UUID) async -> ApprovalDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .deny); return }
                waiting[id] = continuation
                queue.append(Pending(id: id, request: request, form: form))
                onArrival?()
                if queue.count == 1 { arm() }
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, .deny) }
        }
    }

    /// Answers the request on screen. Allowing is ignored until armed; denying never waits.
    /// A card passes its own `id` so a click on one that is fading out cannot answer the next request.
    public func decide(_ decision: ApprovalDecision, for id: UUID? = nil) {
        guard let head = queue.first, id == nil || id == head.id else { return }
        if decision == .deny { resolve(head.id, decision); return }
        guard isArmed else { return }
        resolve(head.id, decision)
    }

    /// Restarts the arming delay when a high-risk card actually reaches the screen, so a click that opened the notch cannot land on it.
    public func cardAppeared(_ id: UUID) {
        if queue.first?.id == id, queue[0].request.risk.isHighStakes { arm() }
    }

    /// Denies everything waiting except what `keep` holds: Stop and a finished turn leave a background task's requests for its owner, and app quit keeps none.
    public func cancelAll(keeping keep: (ApprovalRequest) -> Bool = { _ in false }) {
        let head = queue.first?.id
        let doomed = queue.filter { !keep($0.request) }.map(\.id)
        queue.removeAll { doomed.contains($0.id) }
        let drained = doomed.compactMap { waiting.removeValue(forKey: $0) }
        answeredAt = nil
        if queue.first?.id != head { arm() }
        for continuation in drained { continuation.resume(returning: .deny) }
    }

    private func resolve(_ id: UUID, _ decision: ApprovalDecision) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        let wasCurrent = queue.first?.id == id
        queue.removeAll { $0.id == id }
        if wasCurrent { answeredAt = now(); arm() }
        continuation.resume(returning: decision)
    }

    /// A high-risk head waits `armingDelay`. Any head that arrives or advances within `advanceDelay` of an answer waits out the rest of it,
    /// so the second click of a double-click on the previous card cannot answer this one.
    private func arm() {
        arming?.cancel()
        guard let head = queue.first else { isArmed = true; return }
        let sinceAnswer = answeredAt.map { now() - $0 } ?? advanceDelay
        let delay = head.request.risk.isHighStakes ? armingDelay : advanceDelay - sinceAnswer
        guard delay > .zero else { isArmed = true; return }
        isArmed = false
        arming = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, queue.first?.id == head.id else { return }
            isArmed = true
        }
    }
}
