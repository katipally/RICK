import Foundation
import RChat
import RHome

/// One agent task from launch to its last update: maps the CLI's stream to Rick's events, routes every ask through the approver (first answer wins,
/// no answer denies), writes what the agent did to the audit log, and ends honestly when the agent hangs, crashes, floods, or Rick stops it.
/// Only asks the agent sends reach the approver. The agent's own allow rules answer before that, so a step they allow runs unasked; it is shown as a notice and audited as `agent-policy`.
public actor AgentRun {
    public struct Outcome: Sendable, Equatable {
        public var end: ReplyEnd
        /// The CLI's own session id, if it reported one.
        public var session: String?
    }

    private struct Step { var name: String, argument: String, risk: Risk, began: ContinuousClock.Instant }
    private static let maxText = 400_000

    private let adapter: any AgentAdapter
    private let taskID: TaskID
    private let approver: Approver
    private let audit: (any AuditLogging)?
    private let emit: @Sendable (RickEvent) async -> Void
    private let silence: Duration, limit: Duration, tick: Duration
    private var session: (any AgentSession)?
    private var steps: [String: Step] = [:]
    private var granted: [String: Authorization] = [:]
    private var waiting = 0
    private var stalled: String?
    private var overran = false
    private var finished = false

    /// `silence` is how long the agent may say nothing; `limit` is working time, which excludes waiting for a person to answer. Both pause during an approval.
    public init(adapter: any AgentAdapter, taskID: TaskID, approver: Approver, audit: (any AuditLogging)?, silence: Duration = .seconds(900), limit: Duration = .seconds(7200), tick: Duration = .seconds(1), emit: @escaping @Sendable (RickEvent) async -> Void) {
        self.adapter = adapter; self.taskID = taskID; self.approver = approver; self.audit = audit; self.silence = silence; self.limit = limit; self.tick = tick; self.emit = emit
    }

    private var kind: AgentKind { adapter.kind }

    public func run(prompt: String, cwd: URL, resume: String? = nil) async -> Outcome {
        let live: any AgentSession
        do { live = try await adapter.start(AgentTurn(prompt: prompt, cwd: cwd, taskID: taskID, resume: resume)) }
        catch let error as AgentError {
            switch error { case .notInstalled, .notLoggedIn: return Outcome(end: .unavailable(error.localizedDescription)); default: return Outcome(end: .failed(error.localizedDescription)) }
        } catch { return Outcome(end: .failed(error.localizedDescription)) }
        session = live
        let watchdog = Task { await self.watch() }
        var text = "", end: AgentEnd?, id: String?, approvals: [Task<Void, Never>] = []
        await withTaskCancellationHandler {
            for await update in live.updates {
                idle = .zero
                switch update {
                case .session(let value): id = value; await emit(.notice(text: "\(kind.title) session \(value)"))
                case .text(let delta):
                    guard text.utf8.count < Self.maxText else { continue }
                    text += delta
                    if text.utf8.count >= Self.maxText { text += "\n[output cut here]" }
                    await emit(.textSnapshot(text: text))
                case .toolStarted(let key, let name, let argument, let risk):
                    steps[key] = Step(name: name, argument: argument, risk: risk, began: .now)
                    await emit(.toolStarted(name: name, risk: risk, id: key, argument: String(argument.prefix(300))))
                case .toolFinished(let key, let name, let ok, let result):
                    await finish(key, name: name, ok: ok, result: result)
                case .approval(let request):
                    approvals.append(Task { let (allowed, _) = await self.decide(request); await live.respond(request.id, allow: allowed) })
                case .notice(let note): await emit(.notice(text: note))
                case .finished(let value): end = value; finished = true
                }
            }
        } onCancel: { Task { await live.close() } }
        approvals.forEach { $0.cancel() }
        watchdog.cancel()
        await live.close()
        session = nil
        for key in Array(steps.keys) { await finish(key, name: steps[key]?.name ?? "tool", ok: false, result: "stopped before it reported a result") }
        for (key, authorization) in granted { await approver.finish(authorization, error: "the agent ended before reporting a result", undo: "none"); granted[key] = nil }
        if text.isEmpty, case .completed(let result)? = end, !result.isEmpty { text = String(result.prefix(Self.maxText)); await emit(.textSnapshot(text: text)) }
        return Outcome(end: closing(end, text), session: id)
    }

    private func closing(_ end: AgentEnd?, _ text: String) -> ReplyEnd {
        if let stalled { return .failed(stalled) }
        if overran { return .complete }
        if Task.isCancelled { return .stopped }
        switch end {
        case .completed?: return text.isEmpty ? .failed("\(kind.title) finished without an answer.") : .complete
        case .failed(let message)?: return .failed(message)
        case .interrupted?, nil: return .stopped
        }
    }

    // MARK: watchdog

    private var idle = Duration.zero, worked = Duration.zero

    /// Ticks once a second while nobody is being asked. O(1) per tick.
    private func watch() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: tick)
            guard waiting == 0, !finished, let live = session else { continue }
            idle += tick; worked += tick
            if idle >= silence { stalled = "\(kind.title) said nothing for \(Int(silence.components.seconds)) seconds, so Rick stopped it."; await live.close(); return }
            if worked >= limit {
                overran = true
                await emit(.turnStats(rounds: 1, limit: .wallClock))
                await emit(.notice(text: "\(kind.title) ran out of working time and was stopped."))
                await live.close(); return
            }
        }
    }

    // MARK: approvals and audit

    /// For the Claude Code bridge: its permission prompt arrives as a tool call to Rick instead of a stream update.
    public func approve(_ request: AgentApproval) async -> (allowed: Bool, message: String) { await decide(request) }

    private func decide(_ request: AgentApproval) async -> (allowed: Bool, message: String) {
        if let refusal = request.refusal { return (false, refusal) }
        waiting += 1
        defer { waiting -= 1; idle = .zero }
        do {
            let authorization = try await approver.authorize(ApprovalRequest(tool: request.tool, action: request.action, summary: request.summary, risk: .system, taskID: taskID, caller: "external:\(kind.rawValue)"))
            if let key = request.toolID { granted[key] = authorization } else { await approver.finish(authorization, error: nil, undo: "none") }
            return (true, "")
        } catch { return (false, error.localizedDescription) }
    }

    private func finish(_ key: String, name: String, ok: Bool, result: String) async {
        let step = steps.removeValue(forKey: key)
        let ms = step.map { Int((ContinuousClock.now - $0.began) / .milliseconds(1)) }
        await emit(.toolFinished(name: name, id: key, status: ok ? .done : .failed, result: result, ms: ms))
        if let authorization = granted.removeValue(forKey: key) { await approver.finish(authorization, error: ok ? nil : result, undo: "none"); return }
        guard let audit, let step else { return }
        if step.risk != .read { await emit(.notice(text: "Allowed by \(kind.title)'s own rules, Rick was not asked: \(step.name) \(step.argument.prefix { !$0.isNewline }.prefix(160))")) }
        let shown = Redaction.redact("\(step.name) \(step.argument)")
        let entry = AuditEntry(at: .now, phase: .decided, taskID: taskID, caller: "external:\(kind.rawValue)", tool: kind.rawValue, action: step.name, risk: step.risk,
                               summary: String(shown.prefix { !$0.isNewline }.prefix(200)), argsDigest: Redaction.digest("\(kind.rawValue)\n\(shown)"), decision: .allowed, decidedBy: "agent-policy",
                               result: ok ? "ok" : "error: " + String(result.prefix(200)), outward: step.risk.isOutward, ref: nil, undo: nil)
        do { try await audit.append(entry) } catch { RickLog.fault("Audit could not record \(kind.rawValue) \(step.name): \(error.localizedDescription)") }
    }
}
