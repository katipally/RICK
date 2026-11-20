import Foundation
import RHome
import RStore
import Testing
@testable import RChat
import RTestSupport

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

@MainActor private func settings(alwaysAllow: [String] = [], mode: ApprovalMode = .askOnce) throws -> ConfigFile<RickSettings> {
    let url = TestScratch.url("rick-approver-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    if !alwaysAllow.isEmpty { try file.update { $0.alwaysAllow = alwaysAllow } }
    try file.update { $0.approvalMode = mode }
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
    @Test func aNeverEntryNamesEverythingItsShorterFormCoversButAnAlwaysEntryStaysExact() throws {
        let trash = ApprovalRequest(tool: "files", action: "trash", summary: "Trash", risk: .destructive, scope: "/Users/a/Desktop")
        let write = ApprovalRequest(tool: "files", action: "write", summary: "Write", risk: .reversibleWrite, scope: "/Users/a/Desktop")
        for named in ["files", "files.trash", "files.trash#destructive", "files.trash#destructive@/Users/a/Desktop"] {
            #expect(RememberedPermission(key: named).names(trash), "\(named)")
        }
        for other in ["files.write", "files.trash#system", "files.trash#destructive@/Users/a/Other", "file", "filesx.trash", "mail", ".trash", "files.trash@/Users/a/Desktop"] {
            #expect(!RememberedPermission(key: other).names(trash), "\(other)")
        }
        #expect(RememberedPermission(key: "files.write@/Users/a/Desktop").names(write) && RememberedPermission(key: write.key).names(write))
        #expect(!RememberedPermission(key: "files.write@/Users/a/Desktop").names(ApprovalRequest(tool: "files", action: "write", summary: "x", risk: .destructive, scope: "/Users/a/Desktop")))
        let file = try settings(alwaysAllow: ["files.trash"])
        let approver = Approver(settings: file, presenter: HoldingPresenter(), sessionPass: .declined)
        #expect(!approver.allowsWithoutCard(trash))
    }

    @Test func aShortNeverEntryRefusesAScopedDestructiveCallEvenOnAuto() async throws {
        let file = try settings(mode: .auto)
        try file.update { $0.neverAllow = ["files.trash#destructive"] }
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        let trash = ApprovalRequest(tool: "files", action: "trash", summary: "Trash", risk: .destructive, scope: "/Users/a/Desktop")
        await #expect(throws: ChatError.self) { try await approver.authorize(trash) }
        #expect(!approver.allowsWithoutCard(trash) && presenter.asked.isEmpty)
        let write = ApprovalRequest(tool: "files", action: "write", summary: "Write", risk: .destructive, scope: "/Users/a/Desktop")
        #expect(approver.allowsWithoutCard(write))
    }

    @Test func theFirstAnswerWinsAndALaterOneIsStale() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), audit: audit, sessionPass: .declined)
        let run = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send")) }
        await waitForPending(approver)
        let id = try #require(approver.pending.first?.id)
        #expect(approver.answer(id, .allowOnce, by: .cli) == .accepted)
        #expect(approver.answer(id, .deny, by: .notch) == .staleApproval)
        _ = try await run.value
        let rows = try await audit.recent()
        #expect(rows.first?.entry.decidedBy == "cli" && rows.first?.entry.decision == .allowed)
        #expect(approver.pending.isEmpty)
    }

    @Test func anUnansweredApprovalTimesOutToDenyAndTheLateAnswerIsStale() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), audit: audit, timeout: .milliseconds(40), sessionPass: .declined)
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
        let approver = Approver(settings: try settings(), presenter: presenter, audit: BrokenAudit(), sessionPass: .declined)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.reversibleWrite, inWorkspace: true)) }
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send")) }
    }

    @Test func onlyAWorkspaceReversibleWriteSkipsThePrompt() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, sessionPass: .declined)
        try await approver.authorize(request(.reversibleWrite, inWorkspace: true))
        #expect(presenter.asked.isEmpty)
        for risk in [Risk.reversibleWrite, .externalEffect, .destructive, .system] { try await approver.authorize(request(risk)) }
        #expect(presenter.asked.map(\.risk) == [.reversibleWrite, .externalEffect, .destructive, .system])
    }

    @Test func everyRiskIsRememberedUnderItsOwnKeyAndOldKeysDoNotWidenAccess() async throws {
        let file = try settings(alwaysAllow: ["mail.send", "files.trash", "shell.run", "computer.act"])
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        let calls = [(Risk.externalEffect, "mail", "send"), (.destructive, "files", "trash"), (.system, "shell", "run"), (.destructive, "computer", "act"), (.reversibleWrite, "browse", "click")]
        for (risk, tool, action) in calls { try await approver.authorize(request(risk, tool: tool, action: action)) }
        #expect(presenter.asked.count == 5, "an old unqualified key answers nothing above a reversible write")
        for (risk, tool, action) in calls { try await approver.authorize(request(risk, tool: tool, action: action)) }
        #expect(presenter.asked.count == 5)
        #expect(Set(file.value.alwaysAllow).isSuperset(of: ["mail.send#externalEffect", "files.trash#destructive", "shell.run#system", "computer.act#destructive", "browse.click"]))
        try await approver.authorize(request(.system, tool: "browse", action: "click"))
        #expect(presenter.asked.count == 6, "a remembered harmless click does not cover a risky one")
    }

    @Test func autoModeAllowsEveryRiskWithoutAPromptAndLogsItAsAuto() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.deny)
        let approver = Approver(settings: try settings(mode: .auto), presenter: presenter, audit: audit, sessionPass: .declined)
        for risk in [Risk.reversibleWrite, .externalEffect, .destructive, .system] { try await approver.authorize(request(risk, tool: "t", action: risk.rawValue)) }
        #expect(presenter.asked.isEmpty && approver.pending.isEmpty)
        let rows = try await audit.recent().map(\.entry)
        #expect(rows.count == 4 && rows.allSatisfy { $0.decision == .allowed && $0.decidedBy == "auto" })
    }

    @Test func autoModeAllowsAnUnattendedTask() async throws {
        let presenter = AnsweringPresenter(.deny)
        let approver = Approver(settings: try settings(mode: .auto), presenter: presenter, sessionPass: .declined)
        approver.setUnattended("routine-1", true)
        try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: "routine-1"))
        #expect(presenter.asked.isEmpty)
    }

    @Test func autoModeStillRefusesAHardlineCommand() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(mode: .auto), presenter: presenter, audit: audit, sessionPass: .declined)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\nsudo rm -rf /")) }
        #expect(presenter.asked.isEmpty)
        #expect(try await audit.recent().first?.entry.decision == .refused)
    }

    @Test func askOnceRemembersSystemAndDestructiveRequestsPerScope() async throws {
        let file = try settings()
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        func ask(_ risk: Risk, _ scope: String) async throws { try await approver.authorize(ApprovalRequest(tool: "computer", action: "x", summary: "Do it", risk: risk, scope: scope)) }
        try await ask(.system, "com.t.a"); try await ask(.system, "com.t.a")
        try await ask(.destructive, "com.t.a"); try await ask(.destructive, "com.t.a")
        #expect(presenter.asked.count == 2)
        try await ask(.system, "com.t.b")
        #expect(presenter.asked.count == 3)
        #expect(file.value.alwaysAllow == ["computer.x#system@com.t.a", "computer.x#destructive@com.t.a", "computer.x#system@com.t.b"])
    }

    @Test func aRememberedAnswerDoesNotCoverARunWithNobodyThere() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(alwaysAllow: ["shell.run#system"]), presenter: presenter, sessionPass: .declined)
        approver.setUnattended("routine-1", true)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.system, tool: "shell", action: "run", taskID: "routine-1")) }
        try await approver.authorize(request(.system, tool: "shell", action: "run", taskID: "chat-1"))
        #expect(presenter.asked.isEmpty)
    }

    @Test func mcpIsRememberedPerServer() async throws {
        let file = try settings()
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approve = Approver(settings: file, presenter: presenter, sessionPass: .declined).approval(tool: "mcp", action: "call", risk: .system)
        for server in ["files", "files", "github"] { #expect(await ApprovalScope.$current.withValue(server, operation: { await approve("Call it") })) }
        #expect(presenter.asked.map(\.key) == ["mcp.call#system@files", "mcp.call#system@github"])
    }

    @Test func aSpokenAlwaysAllowIsStillOnlyAllowOnce() async throws {
        let file = try settings()
        let approver = Approver(settings: file, presenter: HoldingPresenter(), sessionPass: .declined)
        let run = Task { try await approver.authorize(request(.system, tool: "shell", action: "run")) }
        await waitForPending(approver)
        approver.answer(try #require(approver.pending.first?.id), .alwaysAllow, by: .voice)
        _ = try await run.value
        #expect(file.value.alwaysAllow.isEmpty)
    }

    @Test func aCommandLineAlwaysAllowIsRemembered() async throws {
        let file = try settings()
        let approver = Approver(settings: file, presenter: HoldingPresenter(), sessionPass: .declined)
        let run = Task { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send")) }
        await waitForPending(approver)
        approver.answer(try #require(approver.pending.first?.id), .alwaysAllow, by: .cli)
        _ = try await run.value
        #expect(file.value.alwaysAllow == ["mail.send#externalEffect"])
    }

    @Test func aSavedKeyIsListedInWords() {
        let app = RememberedPermission(key: "computer.app#system@com.apple.Notes")
        #expect(app.title == "Control an app" && app.scope == "com.apple.Notes" && app.risk == .system)
        let mcp = RememberedPermission(key: "mcp.call#system@my.server@x")
        #expect(mcp.title == "Call MCP tool" && mcp.scope == "my.server@x")
        let plain = RememberedPermission(key: "calendar.create")
        #expect(plain.title == "Create calendar" && plain.scope == nil && plain.risk == nil)
        #expect(RememberedPermission(key: "odd").action.isEmpty && RememberedPermission(key: "").title.isEmpty)
    }

    @Test func hardlineCommandsAreRefusedBeforeAnyPromptAndLogged() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, audit: audit, sessionPass: .declined)
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\nsudo rm -rf /")) }
        #expect(presenter.asked.isEmpty)
        #expect(try await audit.recent().first?.entry.decision == .refused)
    }

    @Test func secretLinesNeverReachTheAuditLog() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit, sessionPass: .declined)
        try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\ncurl -H 'Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123456789' x"))
        let stored = try await audit.recent().map(\.entry.summary).joined()
        #expect(!stored.contains("abcdefghijklmnop"))
    }

    @Test func theAuditKeepsEverythingTheUserWasShownNotTheFirstLine() async throws {
        let audit = AuditStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit, sessionPass: .declined)
        try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run in /tmp:\nrm -rf build\ntoken=hunter2hunter2hunter2hunter2hunter2\nmake deploy-prod"))
        let stored = try #require(try await audit.recent().first?.entry.summary)
        #expect(stored.contains("rm -rf build") && stored.contains("make deploy-prod") && !stored.contains("hunter2hunter2"))
    }

    @Test func requestsAndAnswersAreOnTheTaskStreamWithTheirRisk() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Send it"), events: [.taskCreated(goal: "Send it", origin: "test")])
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), tasks: tasks, sessionPass: .declined)
        try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: record.id))
        let events = try await tasks.events(of: record.id).events.map(\.event)
        let asked = events.compactMap { event -> Risk? in if case .approvalRequested(_, _, _, _, let risk, _) = event { risk } else { nil } }
        let answered = events.compactMap { event -> Surface? in if case .approvalResolved(_, .allowOnce, let by) = event { by } else { nil } }
        #expect(asked == [.externalEffect] && answered == [.notch])
    }

    @Test func anUnattendedTaskIgnoresStandingRulesAndItsSubAgentsAreDeclinedWithoutACard() async throws {
        let audit = AuditStore(database: try .inMemory())
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(alwaysAllow: ["calendar.create"]), presenter: presenter, audit: audit, sessionPass: .declined)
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

    @Test func anUnattendedTaskKeepsWhatItWasDeclinedForAndAnAttendedOneAsksInstead() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, sessionPass: .declined)
        approver.setUnattended("routine-1", true)
        for _ in 0..<2 { await #expect(throws: ChatError.self) { try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", summary: "Send mail to Bob\nSecret body", taskID: "routine-1")) } }
        await #expect(throws: ChatError.self) { try await approver.authorize(request(.system, tool: "shell", action: "run", summary: "Run make deploy", taskID: "routine-1")) }
        #expect(approver.refusals(of: "routine-1") == ["Send mail to Bob", "Send mail to Bob", "Run make deploy"])
        #expect(BlockedRun.note(approver.refusals(of: "routine-1")) == "Blocked, needs approval: Send mail to Bob and 1 more. Routines cannot approve on their own. Try Run now with me.")
        #expect(presenter.asked.isEmpty)
        _ = try await approver.authorize(request(.externalEffect, tool: "mail", action: "send", taskID: "chat-1"))
        #expect(presenter.asked.count == 1 && approver.refusals(of: "chat-1").isEmpty, "an attended run asks the person and records no refusal")
        approver.setUnattended("routine-1", false)
        #expect(approver.refusals(of: "routine-1").isEmpty && BlockedRun.note([]) == nil)
    }

    @Test func aSubAgentRequestKeepsTheTaskItCameFromAsParent() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter, audit: AuditStore(database: try .inMemory()), sessionPass: .declined)
        _ = try await SubAgentContext.$taskID.withValue("child-1") { try await approver.authorize(request(.system, tool: "computer", action: "act", taskID: "task-1")) }
        let asked = try #require(presenter.asked.first)
        #expect(asked.taskID == "child-1" && asked.parentTaskID == "task-1")
        _ = try await approver.authorize(request(.system, tool: "computer", action: "act", taskID: "task-1"))
        #expect(presenter.asked.last?.parentTaskID == nil && presenter.asked.last?.taskLabel == nil)
    }

    @Test func anAnswerThatArrivesTheMomentTheRequestIsAnnouncedStillLandsAndDoesNotLeaveTheCardWaiting() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks, timeout: .seconds(3), sessionPass: .declined)
        for round in 0..<20 {
            let record = try await tasks.create(TaskRecord(goal: "Send it \(round)"), events: [])
            let watcher = Task {
                guard let stream = try? await tasks.subscribe(record.id, since: 0) else { return }
                for await envelope in stream.events {
                    if case .approvalRequested(let id, _, _, _, _, _) = envelope.event { approver.answer(id, .deny, by: .policy); return }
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
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit, sessionPass: .declined)
        #expect(await approver.approval(tool: "mcp", action: "call", risk: .system, taskID: "t-9", caller: "routine")("Call it"))
        let row = try #require(try await audit.recent().first?.entry)
        #expect(row.caller == "routine" && row.taskID == "t-9")
    }

    @Test func anOutwardActionIsMarkedOnItsTaskBeforeItRunsAndAReadIsNot() async throws {
        let tasks = TaskStore(database: try .inMemory())
        let record = try await tasks.create(TaskRecord(goal: "Send it"), events: [])
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), tasks: tasks, sessionPass: .declined)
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
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks, sessionPass: .declined)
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
        let approver = Approver(settings: try settings(), presenter: HoldingPresenter(), tasks: tasks, sessionPass: .declined)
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
        let approver = Approver(settings: try settings(), presenter: AnsweringPresenter(.allowOnce), audit: audit, sessionPass: .declined)
        let authorization = try await approver.authorize(request(.reversibleWrite))
        await approver.finish(authorization, error: nil, undo: "u_abc")
        let rows = try await audit.recent().reversed().map(\.entry)
        #expect(rows.map(\.phase) == [.decided, .finished] && rows[1].undo == "u_abc" && rows[1].result == "ok")
        #expect(try await audit.verify().isIntact)
    }

    @Test func everyRiskClassIsOutwardExceptRead() {
        #expect(Risk.allCases.filter(\.isOutward) == [.reversibleWrite, .externalEffect, .destructive, .system])
    }

    @Test func everyRiskCanBeGrantedUnlessSettingsInsistOnAsking() {
        for risk in Risk.allCases {
            #expect(ApprovalRequest(tool: "shell", action: "run", summary: "Do it", risk: risk).isGrantable)
            #expect(!ApprovalRequest(tool: "shell", action: "run", summary: "Do it", risk: risk, askEveryTime: true).isGrantable)
        }
    }

    @Test func aBackgroundTasksRequestNamesTheTaskAndOthersDoNot() async throws {
        let store = TaskStore(database: try .inMemory())
        _ = try await store.create(TaskRecord(id: "bg1", origin: TaskRecord.backgroundOrigin, goal: String(repeating: "Sort the invoices. ", count: 10)), events: [])
        _ = try await store.create(TaskRecord(id: "chat1", origin: TaskRecord.chatOrigin, goal: "hello"), events: [])
        let presenter = HoldingPresenter()
        let approver = Approver(settings: try settings(), presenter: presenter, tasks: store, timeout: .seconds(60), sessionPass: .declined)
        let background = Task { try await approver.authorize(ApprovalRequest(tool: "mail", action: "send", summary: "Send it", risk: .externalEffect, taskID: "bg1", caller: "task")) }
        let chat = Task { try await approver.authorize(ApprovalRequest(tool: "mail", action: "send", summary: "Send it", risk: .externalEffect, taskID: "chat1", caller: "chat")) }
        for _ in 0..<500 where presenter.asked.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        let byTask = Dictionary(uniqueKeysWithValues: presenter.asked.map { ($0.taskID ?? "", $0.taskLabel) })
        #expect(byTask["bg1"] == String(String(repeating: "Sort the invoices. ", count: 10).prefix(60)))
        #expect(byTask["chat1"] == .some(nil))
        background.cancel(); chat.cancel()
    }
}
