import Foundation
import RHome

public struct ApprovalRequest: Sendable, Equatable {
    public var tool: String
    public var action: String
    public var summary: String
    public var risk: Risk
    /// A change inside the user's workspace that the undo journal covers. The only kind of write that needs no prompt.
    public var inWorkspace: Bool
    /// Narrows a remembered answer, for example to one website. Nil remembers the action everywhere.
    public var scope: String?
    /// Always asked and never auto-allowed or remembered: neither the approval mode nor an "Always allow" answer applies, so a surface should not offer one.
    public var askEveryTime: Bool
    public var taskID: TaskID?
    /// The task a sub-agent's request belongs to, kept when `taskID` is rewritten to the sub-agent's own.
    public var parentTaskID: TaskID?
    /// What the person calls the task, for a card shown away from its chat.
    public var taskLabel: String?
    /// Who asked: the chat, a task, or an external agent's name.
    public var caller: String
    /// `tool.action`, then `#risk` unless it is a reversible write, then `@scope`. The risk keeps an answer about a harmless call from covering a dangerous one under the same name.
    public var key: String { "\(tool).\(action)" + (risk == .reversibleWrite ? "" : "#" + risk.rawValue) + (scope.map { "@" + $0 } ?? "") }

    public init(tool: String, action: String, summary: String, risk: Risk = .system, inWorkspace: Bool = false, scope: String? = nil, askEveryTime: Bool = false, taskID: TaskID? = nil, caller: String = "chat", taskLabel: String? = nil, parentTaskID: TaskID? = nil) {
        self.tool = tool; self.action = action; self.summary = summary; self.risk = risk; self.inWorkspace = inWorkspace
        self.scope = scope; self.askEveryTime = askEveryTime; self.taskID = taskID; self.caller = caller; self.taskLabel = taskLabel; self.parentTaskID = parentTaskID
    }
}

/// A saved `alwaysAllow` key taken apart for Settings. A hand-written key that does not follow `ApprovalRequest.key` still lists, with whatever parts it has.
public struct RememberedPermission: Identifiable, Equatable, Sendable {
    public let key: String
    public let tool: String
    public let action: String
    public let risk: Risk?
    public let scope: String?
    public var id: String { key }
    /// What the permission is for, for example "Browse click" or "MCP call".
    public var title: String { (tool == "mcp" ? "MCP" : tool.capitalized) + (action.isEmpty ? "" : " " + action) }

    public init(key: String) {
        self.key = key
        let at = key.firstIndex(of: "@")
        scope = at.map { String(key[key.index(after: $0)...]) }
        let head = key[..<(at ?? key.endIndex)]
        let hash = head.firstIndex(of: "#")
        risk = hash.flatMap { Risk(rawValue: String(head[head.index(after: $0)...])) }
        let name = head[..<(hash ?? head.endIndex)]
        let dot = name.firstIndex(of: ".")
        tool = String(name[..<(dot ?? name.endIndex)])
        action = dot.map { String(name[name.index(after: $0)...]) } ?? ""
    }
}

/// Limits what "Always allow" covers for an approval asked through a closure that carries only a message, such as one app or one MCP server.
/// The asker sets it around the call, and `Approver.approval` reads it.
public enum ApprovalScope {
    @TaskLocal public static var current: String?
}

/// Shows a request and returns the user's answer. The app supplies one; swap it to change how approvals look.
public protocol ApprovalPresenter: Sendable {
    @MainActor func present(_ request: ApprovalRequest) async -> ApprovalDecision
}

public struct PendingApproval: Sendable, Equatable, Identifiable {
    public let id: String
    public let request: ApprovalRequest
    public let expiresAt: Date
}

/// What `answer` tells a surface. A second answer to the same approval, or one to an approval that timed out, is stale.
public enum AnswerResult: Sendable, Equatable { case accepted, staleApproval }

/// Proof that an action was allowed. `finish` closes its audit trail.
public struct Authorization: Sendable {
    let request: ApprovalRequest
    let ref: Int64?
}

/// A plain yes/no question put to the user, answered on the main actor.
public typealias ApprovalPrompt = @MainActor @Sendable (String) async -> Bool

/// The single gate for every action that changes data or has side effects. Policy decides, surfaces answer, the first answer wins,
/// and nothing runs unless the decision is on the audit log.
@MainActor
public final class Approver {
    private struct Waiting {
        let request: ApprovalRequest
        let expiresAt: Date
        let continuation: CheckedContinuation<(ApprovalDecision, Surface), Never>
        let helpers: [Task<Void, Never>]
    }
    let settings: ConfigFile<RickSettings>
    private let presenter: any ApprovalPresenter
    private let audit: (any AuditLogging)?
    private let tasks: (any TaskStoring)?
    private let timeout: Duration
    private var waiting: [String: Waiting] = [:]
    private var observers: [@MainActor (Change) -> Void] = []
    private var unattended: Set<TaskID> = []
    private var refused: [TaskID: [String]] = [:]

    public enum Change: Sendable, Equatable { case requested(PendingApproval), resolved(String) }

    /// `audit` nil leaves actions unlogged and is for tests only. An unanswered approval is denied after `timeout`.
    public init(settings: ConfigFile<RickSettings>, presenter: any ApprovalPresenter, audit: (any AuditLogging)? = nil, tasks: (any TaskStoring)? = nil, timeout: Duration = .seconds(600)) {
        self.settings = settings; self.presenter = presenter; self.audit = audit; self.tasks = tasks; self.timeout = timeout
    }

    /// Marks a task that nobody watches, such as a routine or `rick run --unattended`. In `askOnce` mode its approvals, and those of the sub-agents it starts, are declined
    /// at once, and no standing "always allow" answers for it. In `auto` mode they are allowed like any other, except Sentinel's question about a new website, which is always declined.
    public func setUnattended(_ id: TaskID, _ on: Bool) {
        refused[id] = nil
        if on { unattended.insert(id) } else { unattended.remove(id) }
    }

    /// What an unattended task asked for and was declined, as one line each in the order asked, until it ends.
    public func refusals(of id: TaskID) -> [String] { refused[id] ?? [] }

    func isUnattended(_ id: TaskID?) -> Bool { id.map(unattended.contains) ?? false }

    /// Bundle IDs the user added in Settings for computer use to ask about every time.
    public var sensitiveApps: [String] { settings.value.sensitiveApps }

    /// Whether Settings lets computer use bring an app forward and use the user's own pointer.
    public var computerRealPointer: Bool { settings.value.computerRealPointer }

    /// Approvals nobody has answered yet, oldest first, for a surface that joins late.
    public var pending: [PendingApproval] {
        waiting.map { PendingApproval(id: $0.key, request: $0.value.request, expiresAt: $0.value.expiresAt) }.sorted { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) }
    }

    /// Tells `handler` when an approval starts waiting and when it is answered, so a surface can follow along without polling.
    public func observe(_ handler: @escaping @MainActor (Change) -> Void) { observers.append(handler) }

    /// Answers one approval from any surface. O(1). Only the first answer counts. `alwaysAllow` means allow once when the answer was spoken.
    @discardableResult
    public func answer(_ id: String, _ decision: ApprovalDecision, by surface: Surface) -> AnswerResult {
        guard let entry = waiting.removeValue(forKey: id) else { return .staleApproval }
        entry.helpers.forEach { $0.cancel() }
        entry.continuation.resume(returning: (decision == .alwaysAllow && (surface == .voice || entry.request.askEveryTime) ? .allowOnce : decision, surface))
        observers.forEach { $0(.resolved(id)) }
        return .accepted
    }

    private func isAuto(_ request: ApprovalRequest) -> Bool { settings.value.approvalMode == .auto && !request.askEveryTime }

    private func allowsWithoutCard(_ request: ApprovalRequest, unattended: Bool) -> Bool {
        (request.risk == .reversibleWrite && request.inWorkspace) || isAuto(request) || (!unattended && !request.askEveryTime && settings.value.alwaysAllow.contains(request.key))
    }

    /// Whether `authorize` would let `request` through now without showing a card, as `authorize` decides it but with no effect: nothing is logged, shown or saved.
    /// A request that would be declined at once, because the run is unattended, also answers false.
    public func allowsWithoutCard(_ request: ApprovalRequest) -> Bool { allowsWithoutCard(request, unattended: isUnattended(request.taskID)) }

    /// Returns when the action may run; throws `ChatError.declined` otherwise, and when the audit log cannot take the decision.
    @discardableResult
    public func authorize(_ request: ApprovalRequest) async throws -> Authorization {
        try Task.checkCancellation()
        var request = request
        let parent = request.taskID, nobodyHere = parent.map(unattended.contains) ?? false
        if request.caller == "task", request.taskLabel == nil, let owner = parent, let record = try? await tasks?.task(owner), record.origin == TaskRecord.backgroundOrigin { request.taskLabel = String(record.goal.prefix(60)) }
        if let child = SubAgentContext.taskID { request.parentTaskID = parent; request.taskID = child; request.caller = "subagent" }
        if let reason = Hardline.violation(tool: request.tool, text: request.summary) {
            await log(request, .refused, by: .policy)
            throw ChatError.declined("Blocked: Rick never does this (\(reason)). Nothing was changed.")
        }
        let auto = isAuto(request)
        if allowsWithoutCard(request, unattended: nobodyHere) {
            let ref = try await record(request, .allowed, by: auto ? .auto : .policy)
            try await markOutward(request)
            return Authorization(request: request, ref: ref)
        }
        let id = Self.newID()
        let expiresAt = Date.now.addingTimeInterval(Double(timeout.components.seconds))
        let requested = RickEvent.approvalRequested(id: id, tool: request.tool, action: request.action, summary: request.summary, risk: request.risk, expiresAt: expiresAt)
        if nobodyHere {
            var shown = request
            shown.taskID = parent
            await emit(shown, requested)
            await emit(shown, .approvalResolved(id: id, decision: .deny, by: .policy))
            await log(request, .denied, by: .policy)
            if let parent { refused[parent, default: []].append(String(Redaction.redact(request.headline).prefix(BlockedRun.headlineLimit))) }
            throw ChatError.declined("No one is here to answer, because this run is unattended, so it was declined. Nothing was changed. Do not retry unless asked.")
        }
        let clock = TurnClock.current
        clock?.pause()
        var announced: Task<Void, Never>?
        let answered: (ApprovalDecision, Surface) = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<(ApprovalDecision, Surface), Never>) in
                // The approval is answerable before anyone is told of it, so an answer that follows the event at once cannot arrive too early.
                announced = Task { await emit(request, requested, status: .needsApproval) }
                guard !Task.isCancelled else { continuation.resume(returning: (.deny, .policy)); return }
                let shown = Task { [presenter] in
                    let answer = await presenter.present(request)
                    self.answer(id, answer, by: .notch)
                }
                let expiry = Task { [timeout] in
                    try? await Task.sleep(for: timeout)
                    self.answer(id, .deny, by: .timeout)
                }
                waiting[id] = Waiting(request: request, expiresAt: expiresAt, continuation: continuation, helpers: [shown, expiry])
                observers.forEach { $0(.requested(PendingApproval(id: id, request: request, expiresAt: expiresAt))) }
            }
        } onCancel: {
            Task { @MainActor in self.answer(id, .deny, by: .policy) }
        }
        await announced?.value
        clock?.resume()
        let (decision, surface) = answered
        await emit(request, .approvalResolved(id: id, decision: decision, by: surface), status: waiting.values.contains { $0.request.taskID == request.taskID } ? nil : .running)
        try Task.checkCancellation()
        guard decision != .deny else {
            await log(request, surface == .timeout ? .timedOut : .denied, by: surface)
            throw ChatError.declined(surface == .timeout ? "No one answered in time, so it was declined. Nothing was changed. Do not retry unless asked."
                                                         : "Declined by the user. Nothing was changed. Do not retry unless asked.")
        }
        let ref = try await record(request, .allowed, by: surface)
        try await markOutward(request)
        if decision == .alwaysAllow {
            do { try settings.update { if !$0.alwaysAllow.contains(request.key) { $0.alwaysAllow.append(request.key) } } }
            catch { RickLog.error("Could not save always-allow for \(request.key): \(error.localizedDescription)") }
        }
        return Authorization(request: request, ref: ref)
    }

    /// Closes the audit trail of an allowed action. A failure here is logged: the action already happened, and the `decided` row stands.
    public func finish(_ authorization: Authorization, error: String?, undo: String?) async {
        guard let audit, authorization.ref != nil else { return }
        var row = Self.row(authorization.request, .allowed, by: .policy)
        row.phase = .finished; row.ref = authorization.ref; row.undo = undo
        row.result = error.map { "error: " + String($0.prefix(200)) } ?? "ok"
        do { try await audit.append(row) } catch { RickLog.fault("Audit could not record the result of \(authorization.request.key): \(error.localizedDescription)") }
    }

    /// Adapts a tool that still asks with a plain summary and a yes/no answer.
    public func approval(tool: String, action: String, risk: Risk, askEveryTime: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> ApprovalPrompt {
        { [self] summary in
            if let destination = Sentinel.destination, (try? await guardOutbound(destination, via: tool, taskID: taskID, caller: caller)) == nil { return false }
            return (try? await authorize(ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk, scope: ApprovalScope.current, askEveryTime: askEveryTime, taskID: taskID, caller: caller))) != nil
        }
    }

    private static func newID() -> String { "a_" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(6) }

    private static func row(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) -> AuditEntry {
        let shown = Redaction.redact(request.summary)
        return AuditEntry(at: .now, phase: .decided, taskID: request.taskID, caller: request.caller, tool: request.tool, action: request.action, risk: request.risk,
                          summary: shown, argsDigest: Redaction.digest("\(request.tool)\n\(request.action)\n" + shown),
                          decision: decision, decidedBy: surface.rawValue, result: nil, outward: request.risk.isOutward, ref: nil, undo: nil)
    }

    /// Fails closed: an action whose decision cannot be written does not run.
    private func record(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) async throws -> Int64? {
        guard let audit else { return nil }
        do { return try await audit.append(Self.row(request, decision, by: surface)) }
        catch {
            RickLog.error("Audit write failed for \(request.key): \(error.localizedDescription)")
            throw ChatError.unavailable("Rick could not write its audit log, so it did not act. Check free disk space.")
        }
    }

    /// For decisions that stop the action anyway, so a failed write changes nothing.
    func log(_ request: ApprovalRequest, _ decision: AuditEntry.Decision, by surface: Surface) async {
        do { _ = try await record(request, decision, by: surface) } catch {}
    }

    /// Written before the action runs, so a crash inside it is never rerun. Fails closed like the audit log.
    private func markOutward(_ request: ApprovalRequest) async throws {
        guard request.risk.isOutward, let id = request.taskID, let tasks else { return }
        do {
            _ = try await tasks.update(id) { record in
                if record.status.isWorking, record.outwardAt == nil { record.outwardAt = .now }
                return []
            }
        } catch {
            RickLog.error("Could not mark \(request.key) as outward: \(error.localizedDescription)")
            throw ChatError.unavailable("Rick could not record this action on its task, so it did not act. Check free disk space.")
        }
    }

    /// `status` moves a task that is working to `needsApproval` while an approval is open, and back to `running` when none is left.
    private func emit(_ request: ApprovalRequest, _ event: RickEvent, status: TaskStatus? = nil) async {
        guard let id = request.taskID, let tasks else { return }
        do {
            _ = try await tasks.update(id) { record in
                guard let status, record.status.isWorking, record.status != status else { return [event] }
                record.status = status; record.updatedAt = .now
                return [event, .taskStatus(status: status, reason: "approval")]
            }
        } catch { RickLog.error("Could not publish an approval event: \(error.localizedDescription)") }
    }
}
