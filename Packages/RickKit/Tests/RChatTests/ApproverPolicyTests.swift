import Foundation
import RHome
import RStore
import Testing
@testable import RChat

@MainActor private final class HoldingPresenter: ApprovalPresenter {
    private(set) var asked: [ApprovalRequest] = []
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        asked.append(request)
        try? await Task.sleep(for: .seconds(60))
        return .deny
    }
}

@MainActor private final class AnsweringPresenter: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

private struct BrokenAudit: AuditLogging {
    func append(_ entry: AuditEntry) async throws -> Int64 { throw ChatError.unavailable("disk full") }
}

@MainActor private func settings(alwaysAllow: [String] = []) throws -> ConfigFile<RickSettings> {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-approver-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    if !alwaysAllow.isEmpty { try file.update { $0.alwaysAllow = alwaysAllow } }
    return file
}

@MainActor private func request(_ risk: Risk, tool: String = "calendar", action: String = "create", summary: String = "Do it", inWorkspace: Bool = false, taskID: TaskID? = nil) -> ApprovalRequest {
    ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk, inWorkspace: inWorkspace, taskID: taskID)
}

@MainActor private func waitForPending(_ approver: Approver) async {
    for _ in 0..<500 where approver.pending.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor
struct ApproverPolicyTests {
    @Test func theFirstAnswerWinsAndALaterOneIsStale() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), audit: audit)
        let run = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send")) }
        await waitForPending(approver)
        let id = try #require(approver.pending.first?.id)
        #expect(approver.answer(id, .allowOnce, by: .phone("ab12")) == .accepted)
        #expect(approver.answer(id, .deny, by: .notch) == .staleApproval)
        _ = try await run.value
        let rows = try await audit.recent()
        #expect(rows.first?.entry.decidedBy == "phone:ab12" && rows.first?.entry.decision == .allowed)
        #expect(approver.pending.isEmpty)
    }

    @Test func anUnansweredApprovalTimesOutToDenyAndTheLateAnswerIsStale() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), audit: audit, timeout: .milliseconds(40))
        let run = Task { try await approver.authorize(request(.destructive, tool: "files", action: "trash")) }
        await waitForPending(approver)
        let id = try #require(approver.pending.first?.id)
        await #expect(throws: ChatError.self) { _ = try await run.value }
        #expect(approver.answer(id, .allowOnce, by: .notch) == .staleApproval)
        let row = try #require(try await audit.recent().first)
        #expect(row.entry.decision == .timedOut && row.entry.decidedBy == "timeout")
    }

    @Test func anActionWhoseDecisionCannotBeLoggedDoesNotRun() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, audit: BrokenAudit())
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.reversibleWrite, inWorkspace: true)) }
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send")) }
    }

    @Test func onlyAWorkspaceReversibleWriteSkipsThePrompt() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter)
        try await approver.authorize(request(.reversibleWrite, inWorkspace: true))
        #expect(presenter.asked.isEmpty)
        for risk in [Risk.reversibleWrite, .externalEffect, .destructive, .system] { try await approver.authorize(request(risk)) }
        #expect(presenter.asked.map(\.risk) == [.reversibleWrite, .externalEffect, .destructive, .system])
    }

    @Test func onlyAReversibleWriteIsRememberedAndOldKeysDoNotWidenAccess() async throws {
        let file = try settings(alwaysAllow: ["mail.send", "files.trash", "shell.run", "computer.act"])
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approver = Approver(settings: file, presenter: presenter)
        for (risk, tool, action) in [(Risk.externalEffect, "mail", "send"), (.destructive, "files", "trash"), (.system, "shell", "run"), (.destructive, "computer", "act")] {
            try await approver.authorize(request(risk, tool: tool, action: action))
        }
        #expect(presenter.asked.count == 4)
        try await approver.authorize(request(.reversibleWrite, tool: "browse", action: "click"))
        try await approver.authorize(request(.reversibleWrite, tool: "browse", action: "click"))
        #expect(presenter.asked.count == 5)
        #expect(file.value.alwaysAllow.contains("browse.click") && file.value.alwaysAllow.count == 5)
    }

    @Test func hardlineCommandsAreRefusedBeforeAnyPromptAndLogged() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, audit: audit)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\nsudo rm -rf /")) }
        #expect(presenter.asked.isEmpty)
        #expect(try await audit.recent().first?.entry.decision == .refused)
    }

    @Test func secretLinesNeverReachTheAuditLog() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit)
        try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\ncurl -H 'Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123456789' x"))
        let stored = try await audit.recent().map(\.entry.summary).joined()
        #expect(!stored.contains("abcdefghijklmnop"))
    }

    @Test func theAuditKeepsEverythingTheUserWasShownNotTheFirstLine() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit)
        try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\nrm -rf build\ntoken=hunter2hunter2hunter2hunter2hunter2\nmake deploy-prod"))
        let stored = try #require(try await audit.recent().first?.entry.summary)
        #expect(stored.contains("rm -rf build") && stored.contains("make deploy-prod") && !stored.contains("hunter2hunter2"))
    }

    @Test func requestsAndAnswersAreOnTheTaskStreamWithTheirRisk() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Send it"), events: [.taskCreated(goal: "Send it", origin: "test")])
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), tasks: tasks)
        try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id))
        let events = try await tasks.events(of: record.id).events.map(\.event)
        let asked = events.compactMap { event -> Risk? in if case .approvalRequested(_, _, _, _, let risk, _) = event { risk } else { nil } }
        let answered = events.compactMap { event -> Surface? in if case .approvalResolved(_, .allowOnce, let by) = event { by } else { nil } }
        #expect(asked == [.externalEffect] && answered == [.notch])
    }

    @Test func anUnattendedTaskIgnoresStandingRulesAndItsSubAgentsAreDeclinedWithoutACard() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(alwaysAllow: ["calendar.create"]), presenter: presenter, audit: audit)
        approver.setUnattended("routine-1", true)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.reversibleWrite, taskID: "routine-1")) }
        await #expect(throws: ChatError.self) {
            try await SubAgentContext.$taskID.withValue("child-1") { try await approver.authorize(request(.system, tool: "computer", action: "act", taskID: "routine-1")) }
        }
        #expect(presenter.asked.isEmpty && approver.pending.isEmpty)
        let rows = try await audit.recent().map(\.entry)
        #expect(rows.count == 2 && rows.allSatisfy { $0.decision == .denied && $0.decidedBy == "policy" })
        _ = try await approver.authorize(request(.reversibleWrite, taskID: "chat-1"))
        approver.setUnattended("routine-1", false)
        _ = try await approver.authorize(request(.reversibleWrite, taskID: "routine-1"))
        #expect(presenter.asked.isEmpty, "the standing rule answers once the task is no longer unattended")
    }

    @Test func anAnswerThatArrivesTheMomentTheRequestIsAnnouncedStillLandsAndDoesNotLeaveTheCardWaiting() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks, timeout: .seconds(3))
        for round in 0..<20 {
            let record = try await tasks.create(TaskRecord(goal: "Send it \(round)"), events: [])
            let watcher = Task {
                guard let stream = try? await tasks.subscribe(record.id, since: 0) else { return }
                for await envelope in stream.events {
                    if case .approvalRequested(let id, _, _, _, _, _) = envelope.event { await approver.answer(id, .deny, by: .policy); return }
                }
            }
            let began = ContinuousClock.now
            await #expect(throws: ChatError.self) { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id)) }
            #expect(ContinuousClock.now - began < .seconds(2), "round \(round) waited for the timeout")
            watcher.cancel()
        }
    }

    @Test func anApprovalAskedThroughTheAdapterKeepsItsCallerAndTask() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit)
        #expect(await approver.approval(tool: "mcp", action: "call", risk: .system, taskID: "t-9", caller: "routine")("Call it"))
        let row = try #require(try await audit.recent().first?.entry)
        #expect(row.caller == "routine" && row.taskID == "t-9")
    }

    @Test func anOutwardActionIsMarkedOnItsTaskBeforeItRunsAndAReadIsNot() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Send it"), events: [])
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), tasks: tasks)
        try await approver.authorize(request(.read, taskID: record.id))
        #expect(try await tasks.task(record.id)?.outwardAt == nil)
        try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id))
        #expect(try await tasks.task(record.id)?.outwardAt != nil)
        try await tasks.recoverInterrupted()
        #expect(try await tasks.task(record.id)?.outcome == .interrupted)
    }

    @Test func aTaskNeedsApprovalWhileACardIsOpenAndRunsAgainWhenNoneIsLeft() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Send two"), events: [])
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks)
        func status() async throws -> TaskStatus? { try await tasks.task(record.id)?.status }
        func settle(_ wanted: TaskStatus) async throws { for _ in 0..<500 where try await status() != wanted { try await Task.sleep(for: .milliseconds(5)) } }
        let first = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id)) }
        let second = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "reply", taskID: record.id)) }
        for _ in 0..<500 where approver.pending.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await settle(.needsApproval)
        #expect(try await status() == .needsApproval)
        let ids = approver.pending.map(\.id)
        approver.answer(ids[0], .allowOnce, by: .notch)
        _ = try await first.value
        #expect(try await status() == .needsApproval, "one card is still open")
        approver.answer(ids[1], .deny, by: .notch)
        _ = try? await second.value
        try await settle(.running)
        #expect(try await status() == .running)
        let changes = try await tasks.events(of: record.id).events.compactMap { if case .taskStatus(let status, _) = $0.event { status } else { nil } }
        #expect(changes == [.needsApproval, .running])
    }

    @Test func anUnattendedDenialDoesNotFlickerTheTaskStatusAndATaskThatEndedIsNotRevived() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Quiet"), events: [])
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks)
        approver.setUnattended(record.id, true)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id)) }
        #expect(try await tasks.task(record.id)?.status == .running)
        let done = try await tasks.create(TaskRecord(goal: "Done", status: .completed), events: [])
        let late = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: done.id)) }
        await waitForPending(approver)
        #expect(try await tasks.task(done.id)?.status == .completed)
        approver.answer(try #require(approver.pending.first?.id), .allowOnce, by: .notch)
        _ = try await late.value
        #expect(try await tasks.task(done.id)?.status == .completed)
    }

    @Test func finishLinksTheResultToTheDecisionAndKeepsTheUndoId() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit)
        let authorization = try await approver.authorize(request(.reversibleWrite))
        await approver.finish(authorization, error: nil, undo: "u_abc")
        let rows = try await audit.recent().reversed().map(\.entry)
        #expect(rows.map(\.phase) == [.decided, .finished] && rows[1].undo == "u_abc" && rows[1].result == "ok")
        #expect(try await audit.verify().isIntact)
    }

    @Test func everyRiskClassIsOutwardExceptRead() {
        #expect(Risk.allCases.filter(\.isOutward) == [.reversibleWrite, .externalEffect, .destructive, .system])
        #expect(Risk.allCases.filter(\.canRemember) == [.reversibleWrite])
    }
}
