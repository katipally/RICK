import Foundation
import FoundationModels
import RHome
import RStore
import Testing
@testable import RChat
import RTestSupport

@MainActor private final class Answering: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    private var gate: CheckedContinuation<Void, Never>?
    var holding = false
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        asked.append(request)
        if holding { await withCheckedContinuation { gate = $0 } }
        return decision
    }
    func release() { holding = false; gate?.resume(); gate = nil }
}

@MainActor private func settings() -> ConfigFile<RickSettings> {
    let file = ConfigFile(url: TestScratch.url("rick-pass-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try? file.update { $0.approvalMode = .askOnce }
    return file
}

private func request(_ tool: String, _ action: String, _ risk: Risk, askEveryTime: Bool = false, taskID: TaskID? = nil, caller: String = "chat", summary: String = "Do it") -> ApprovalRequest {
    ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk, askEveryTime: askEveryTime, taskID: taskID, caller: caller)
}

/// Approves the cards that must come before the pass is offered, then leaves the presenter answering as it did.
@MainActor private func warmUp(_ approver: Approver, _ presenter: Answering) async throws {
    let before = presenter.decision
    presenter.decision = .allowOnce
    for index in 0..<Approver.passOfferAfter { try await approver.authorize(request("warm", "up\(index)", .system)) }
    presenter.decision = before
}

/// Runs `body` as a call a turn's trust ledger checked, the only kind the pass may cover.
@MainActor private func asTurn(_ body: nonisolated(nonsending) () async throws -> Void) async rethrows { try await ApprovalScope.$turnChecked.withValue(true, operation: body) }

@MainActor private func passCards(_ presenter: Answering) -> [ApprovalRequest] { presenter.asked.filter { $0.key == "session.pass" } }

@MainActor
struct SessionPassTests {
    @Test func noPassIsOfferedOnTheFirstCardsAndItOnlyAppearsAfterEnoughApprovals() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            for index in 0..<Approver.passOfferAfter - 1 { try await approver.authorize(request("mail", "send\(index)", .externalEffect)) }
            #expect(passCards(presenter).isEmpty && approver.sessionPass == .notAsked)
            try await approver.authorize(request("mail", "send", .externalEffect))
            #expect(passCards(presenter).isEmpty)
            try await approver.authorize(request("mail", "send", .externalEffect))
            #expect(passCards(presenter).count == 1 && approver.sessionPass == .granted)
        }
    }

    @Test func declinedCardsDoNotCountTowardThePassOffer() async throws {
        let presenter = Answering(.deny)
        let approver = Approver(settings: settings(), presenter: presenter)
        for _ in 0..<Approver.passOfferAfter + 1 { _ = try? await approver.authorize(request("mail", "send", .externalEffect)) }
        #expect(passCards(presenter).isEmpty && approver.sessionPass == .notAsked)
    }

    @Test func aDestructiveOrAskEveryTimeCardNeverGetsThePassOffer() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            try await approver.authorize(request("files", "delete", .destructive))
            try await approver.authorize(request("computer", "act", .system, askEveryTime: true))
            #expect(passCards(presenter).isEmpty && approver.sessionPass == .notAsked)
            try await approver.authorize(request("mail", "send", .externalEffect))
            #expect(passCards(presenter).count == 1)
        }
    }

    @Test func allowingThePassOfferLetsTheRequestThrough() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce), audit = AuditStore(database: try .inMemory())
            let approver = Approver(settings: settings(), presenter: presenter, audit: audit)
            try await warmUp(approver, presenter)
            try await approver.authorize(request("mail", "send", .externalEffect))
            #expect(passCards(presenter).count == 1 && approver.sessionPass == .granted)
            #expect(passCards(presenter)[0].headline == "Let Rick act freely until you quit Rick?")
            let rows = try await audit.recent().map(\.entry).filter { $0.tool == "mail" }
            #expect(rows.first?.decidedBy == "session pass" && rows.first?.decision == .allowed)
        }
    }

    @Test func grantedAllowsEveryKindOfRequestWithoutACardAndAuditsEach() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce), audit = AuditStore(database: try .inMemory())
            let approver = Approver(settings: settings(), presenter: presenter, audit: audit)
            try await warmUp(approver, presenter)
            try await approver.authorize(request("shell", "run", .system))
            let before = presenter.asked.count
            let all = [request("mail", "send", .externalEffect, askEveryTime: true), request("files", "delete", .destructive), request("apps", "act", .destructive, askEveryTime: true),
                       request("mcp", "call", .system, caller: "mcp"), request("app", "run", .read, caller: "rick app"), request("computer", "act", .destructive, askEveryTime: true)]
            for each in all { try await approver.authorize(each); #expect(approver.allowsWithoutCard(each)) }
            #expect(presenter.asked.count == before)
            let rows = try await audit.recent().map(\.entry).filter { $0.decidedBy == "session pass" }
            #expect(rows.count == all.count + 1)
        }
    }

    @Test func aNotedChangeIsLabelledSessionPassOnlyWhileThePassIsHeld() async throws {
        try await asTurn {
            let audit = AuditStore(database: try .inMemory())
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter, audit: audit)
            try await warmUp(approver, presenter)
            let write = request("app", "set", .reversibleWrite)
            let before = try await approver.note(write)
            await approver.finish(before, error: nil, undo: nil)
            try await approver.authorize(request("shell", "run", .system))
            let after = try await approver.note(write)
            await approver.finish(after, error: nil, undo: nil)
            let by = try await audit.recent().map(\.entry).filter { $0.tool == "app" }.map(\.decidedBy)
            #expect(by.filter { $0 == "policy" }.count == 2 && by.filter { $0 == "session pass" }.count == 2)
        }
    }

    @Test func concurrentFirstRequestsShareOnePassCard() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            presenter.holding = true
            let runs = (0..<3).map { index in Task { try await approver.authorize(request("tool\(index)", "go", .system, taskID: TaskID())) } }
            try await Task.sleep(for: .milliseconds(100))
            presenter.release()
            for run in runs { _ = try await run.value }
            #expect(passCards(presenter).count == 1 && presenter.asked.filter { $0.tool != "warm" }.count == 1)
        }
    }

    @Test func notNowFallsBackToNormalCardsForTheRestOfTheLaunch() async throws {
        try await asTurn {
            let presenter = Answering(.deny)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            await #expect(throws: ChatError.self) { try await approver.authorize(request("mail", "send", .externalEffect)) }
            #expect(approver.sessionPass == .declined)
            presenter.decision = .allowOnce
            try await approver.authorize(request("mail", "send", .externalEffect))
            try await approver.authorize(request("files", "delete", .destructive))
            #expect(presenter.asked.filter { $0.tool != "warm" }.map(\.key) == ["session.pass", "mail.send#externalEffect", "mail.send#externalEffect", "files.delete#destructive"])
        }
    }

    @Test func notNowSurvivesStopAndNewTasksButEachActionStillAsks() async throws {
        try await asTurn {
            let presenter = Answering(.deny)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            await #expect(throws: ChatError.self) { try await approver.authorize(request("mail", "send", .externalEffect, taskID: TaskID())) }
            approver.endSessionPass()
            #expect(approver.sessionPass == .declined)
            presenter.decision = .allowOnce
            try await approver.authorize(request("mail", "send", .externalEffect, taskID: TaskID()))
            #expect(presenter.asked.filter { $0.key == "session.pass" }.count == 1)
            #expect(presenter.asked.filter { $0.key == "mail.send#externalEffect" }.count == 2)
        }
    }

    @Test func endingThePassAsksAgainOnTheNextAction() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            try await approver.authorize(request("shell", "run", .system))
            approver.endSessionPass()
            #expect(approver.sessionPass == .notAsked)
            try await approver.authorize(request("shell", "run", .system))
            #expect(presenter.asked.filter { $0.key == "session.pass" }.count == 2)
        }
    }

    @Test func thePassNeverCoversSelfConfigCardsButCoversOtherAskEveryTimeOnes() async throws {
        try await asTurn {
            let presenter = Answering(.deny)
            let approver = Approver(settings: settings(), presenter: presenter, sessionPass: .granted)
            for tool in ["settings", "models", "connections", "schedule", "memory", "task"] {
                let selfConfig = request(tool, "change", .system, askEveryTime: true)
                #expect(!approver.allowsWithoutCard(selfConfig), "\(tool)")
                await #expect(throws: ChatError.self) { try await approver.authorize(selfConfig) }
            }
            #expect(presenter.asked.count == 6)
            for other in [request("computer", "click", .reversibleWrite, askEveryTime: true), request("mail", "send", .externalEffect, askEveryTime: true)] {
                try await approver.authorize(other)
                #expect(approver.allowsWithoutCard(other))
            }
            #expect(presenter.asked.count == 6)
        }
    }

    @Test func thePassNeverStandsInForACallTheTurnKeepsOutsideIt() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter, sessionPass: .granted)
            let reply = request("mail", "reply", .externalEffect)
            try await ApprovalScope.$outsidePass.withValue(true) {
                #expect(!approver.allowsWithoutCard(reply))
                try await approver.authorize(reply)
            }
            #expect(presenter.asked.map(\.key) == ["mail.reply#externalEffect"])
            try await approver.authorize(reply)
            #expect(presenter.asked.count == 1, "the same call the ledger lets the pass cover asks nothing")
        }
    }

    @Test func aRequestNoTurnCheckedNeverRidesThePassNorGetsItOffered() async throws {
        let presenter = Answering(.allowOnce)
        let granted = Approver(settings: settings(), presenter: presenter, sessionPass: .granted)
        for each in [request("mail", "send", .externalEffect, caller: "external:claude"), request("files", "trash", .destructive), request("reminders", "create", .reversibleWrite, caller: "download")] {
            #expect(!granted.allowsWithoutCard(each))
            try await granted.authorize(each)
        }
        #expect(presenter.asked.count == 3, "an approval with no turn behind it (a coding agent, a browser download) asks")
        let fresh = Approver(settings: settings(), presenter: presenter)
        for index in 0...Approver.passOfferAfter { try await fresh.authorize(request("mail", "send\(index)", .externalEffect)) }
        #expect(passCards(presenter).isEmpty && fresh.sessionPass == .notAsked)
    }

    @Test func anOutsideCallAsksUnderThePassEvenForWhatAnEmptyLedgerAllows() async throws {
        let presenter = Answering(.allowOnce)
        let approver = Approver(settings: settings(), presenter: presenter, sessionPass: .granted)
        try await asTurn {
            for origin in CallOrigin.allCases {
                try await OutsideCall.run("files", try GeneratedContent(json: #"{"action":"trash","path":"~/a.txt"}"#), origin: origin) {
                    #expect(!approver.allowsWithoutCard(request("files", "trash", .destructive)), "\(origin)")
                    try await approver.authorize(request("files", "trash", .destructive))
                }
            }
        }
        #expect(presenter.asked.count == CallOrigin.allCases.count, "an outside call inside a turn's scope still asks")
    }

    @Test func thePassIsNotOfferedOnACallItWouldNotCover() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            _ = try await ApprovalScope.$outsidePass.withValue(true) { try await approver.authorize(request("mail", "send", .externalEffect)) }
            #expect(passCards(presenter).isEmpty && approver.sessionPass == .notAsked)
            try await approver.authorize(request("mail", "send", .externalEffect))
            #expect(passCards(presenter).count == 1)
        }
    }

    @Test func hardRefusalsStillRefuseUnderThePass() async throws {
        try await asTurn {
            let file = settings()
            try file.update { $0.sentinelMode = .all; $0.sentinelBlock = ["evil.test"] }
            let approver = Approver(settings: file, presenter: Answering(.allowOnce), sessionPass: .granted)
            await #expect(throws: ChatError.self) { try await approver.authorize(request("shell", "run", .system, summary: "csrutil disable")) }
            await #expect(throws: ChatError.self) { try await approver.guardOutbound("https://evil.test/x", via: "web", taskID: nil, caller: "chat") }
        }
    }

    @Test func anUnattendedRunIsAllowedWithThePassAndDeclinedWithoutIt() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            let task = TaskID()
            approver.setUnattended(task, true)
            await #expect(throws: ChatError.self) { try await approver.authorize(request("mail", "send", .externalEffect, taskID: task)) }
            #expect(presenter.asked.isEmpty && approver.sessionPass == .notAsked)
            let granted = Approver(settings: settings(), presenter: presenter, sessionPass: .granted)
            granted.setUnattended(task, true)
            try await granted.authorize(request("mail", "send", .externalEffect, taskID: task))
            #expect(presenter.asked.isEmpty)
        }
    }

    @Test func aStoppedPassCardLeavesItUnasked() async throws {
        try await asTurn {
            let presenter = Answering(.allowOnce)
            let approver = Approver(settings: settings(), presenter: presenter)
            try await warmUp(approver, presenter)
            presenter.holding = true
            let run = Task { try await approver.authorize(request("shell", "run", .system)) }
            try await Task.sleep(for: .milliseconds(100))
            run.cancel()
            _ = await run.result
            #expect(approver.sessionPass == .notAsked)
        }
    }

    @Test func thePassCardIsOnTheStreamOfTheTaskThatTriggeredIt() async throws {
        try await asTurn {
            let tasks = TaskStore(database: try .inMemory())
            let record = try await tasks.create(TaskRecord(goal: "Read it"), events: [.taskCreated(goal: "Read it", origin: "test")])
            let presenter = Answering(.deny)
            let approver = Approver(settings: settings(), presenter: presenter, tasks: tasks)
            try await warmUp(approver, presenter)
            _ = try? await approver.authorize(request("shell", "run", .system, taskID: record.id))
            let events = try await tasks.events(of: record.id).events.map(\.event)
            let tools = events.compactMap { event -> String? in if case .approvalRequested(_, let tool, _, _, _, _) = event { tool } else { nil } }
            #expect(tools.first == Approver.passTool)
        }
    }
}
