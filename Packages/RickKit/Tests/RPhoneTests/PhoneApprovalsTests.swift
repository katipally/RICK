import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync
import RTestSupport
import Testing
@testable import RPhone

private struct IdleDelegate: TaskDelegating {
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "t", title: "", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws {}
}

@MainActor private final class HoldingPresenter: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        try? await Task.sleep(for: .seconds(60))
        return .deny
    }
}

/// A Mac with one pending approval from a background task, an iPhone that was seen lately, and the phone's answer written the way the phone writes it.
@MainActor private final class Rig {
    let database = try! RickDatabase.inMemory()
    let sync = FakeSync()
    let approver: Approver
    let approvals: PhoneApprovals
    var outcome: Task<Authorization?, Never>?
    var promptID = ""

    init() throws {
        let settings = ConfigFile(url: TestScratch.url("settings-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        approver = Approver(settings: settings, presenter: HoldingPresenter(), sessionPass: .declined)
        let device = MacDeviceInfo(id: "mac1", name: "Ada's Mac", model: "Mac", appVersion: "1")
        let relay = MacWorkRelay(sync: sync, database: database, delegate: IdleDelegate(), tasks: TaskStore(database: database), engineEvents: { _, _ in throw CancellationError() }, approver: approver, device: device)
        approvals = PhoneApprovals(approver: approver, sync: sync, database: database, relay: relay, away: { true }, device: device, notify: { false })
    }

    /// Asks for `risk` and waits until the prompt is on its way to the phone.
    func ask(risk: Risk, summary: String = "Trash 3 files") async throws {
        try await database.writer.write { try $0.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at) VALUES ('phone1', 'Ada''s iPhone', 'ios', 'online', ?)", arguments: [Date.now]) }
        approvals.start()
        let request = ApprovalRequest(tool: "files", action: "trash", summary: summary, risk: risk, caller: "task")
        outcome = Task { [approver] in try? await approver.authorize(request) }
        for _ in 0..<600 where approver.pending.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        promptID = try #require(approver.pending.first?.id)
        for _ in 0..<600 where try await state() == nil { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<600 where sync.registered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }

    func state() async throws -> String? { try await database.reader.read { [promptID] in try String.fetchOne($0, sql: "SELECT state FROM approval_prompt WHERE id = ?", arguments: [promptID]) } }

    /// The phone's decision row, with any field changed the way a tampered or stale phone might.
    func decide(_ decision: String, holdMs: Int = 0, changing column: String? = nil, to value: String? = nil, id: String? = nil) async throws {
        let target = id ?? promptID
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE approval_prompt SET decision = ?, hold_ms = ? WHERE id = ?", arguments: [decision, holdMs, target])
            if let column { try db.execute(sql: "UPDATE approval_prompt SET \(column) = ? WHERE id = ?", arguments: [value, target]) }
        }
        for sink in sync.registered { await sink.synced([SyncKey(.approvalDecision, SyncName.decision(target))]) }
    }

    /// Whatever the Mac does after a decision runs in the main actor's queue, so wait for the chain to drain by polling the row.
    func settled() async throws -> String? {
        for _ in 0..<200 where try await state() == "pending" && !approver.pending.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(30))
        return try await state()
    }

    func stillWaiting() -> Bool { approver.pending.contains { $0.id == promptID } }
}

@MainActor struct PhoneApprovalsTests {
    @Test func aMatchingAllowOnceForALowRiskActionIsAnsweredAndRecordedAsFromThePhone() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite)
        try await rig.decide("allowOnce")
        #expect(try await rig.settled() == "allowed")
        #expect(!rig.stillWaiting())
        let who = try await rig.database.reader.read { [id = rig.promptID] in try String.fetchOne($0, sql: "SELECT decided_by FROM approval_prompt WHERE id = ?", arguments: [id]) }
        #expect(who == "phone:Ada's iPhone")
    }

    @Test func aDecisionForAnUnknownPromptIsIgnored() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite)
        try await rig.decide("allowOnce", id: "no-such-prompt")
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.stillWaiting())
    }

    @Test func anUnknownDecisionIsIgnoredAndAScopeNeedsTheHold() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite)
        for (decision, held) in [("bogus", WorkLimits.holdToAllowMs), ("allowHour", 0), ("allowHour", WorkLimits.holdToAllowMs - 1), ("alwaysAllow", 0)] {
            try await rig.decide(decision, holdMs: held)
            try await Task.sleep(for: .milliseconds(20))
            #expect(rig.stillWaiting(), "\(decision) held \(held)")
        }
        try await Task.sleep(for: .milliseconds(600))
        try await rig.decide("allowHour", holdMs: WorkLimits.holdToAllowMs)
        #expect(try await rig.settled() == "allowed")
    }

    @Test func aContentMismatchRejectsAnAllowButStillHonorsADeny() async throws {
        for column in ["summary", "tool", "action", "risk", "truncated"] {
            let rig = try Rig()
            try await rig.ask(risk: .reversibleWrite)
            try await rig.decide("allowOnce", changing: column, to: column == "truncated" ? "1" : "tampered")
            try await Task.sleep(for: .milliseconds(30))
            #expect(rig.stillWaiting(), "an allow with a changed \(column) is ignored")
            try await rig.decide("deny", changing: column, to: column == "truncated" ? "1" : "tampered")
            #expect(try await rig.settled() == "denied", "a deny is honored whatever the content says (\(column))")
        }
    }

    @Test func aHighRiskAllowNeedsTheHoldAndTheArmingDelay() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .destructive)
        try await rig.decide("allowOnce", holdMs: WorkLimits.holdToAllowMs - 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.stillWaiting(), "a short hold is not an allow")
        try await rig.decide("allowOnce", holdMs: WorkLimits.holdToAllowMs)
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.stillWaiting(), "an allow inside the arming delay is not an allow")
        try await Task.sleep(for: .milliseconds(600))
        try await rig.decide("allowOnce", holdMs: WorkLimits.holdToAllowMs)
        #expect(try await rig.settled() == "allowed")
    }

    @Test func aTruncatedPromptCanOnlyBeDenied() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite, summary: String(repeating: "x", count: WorkLimits.summaryMax + 50))
        let truncated = try await rig.database.reader.read { [id = rig.promptID] in try Bool.fetchOne($0, sql: "SELECT truncated FROM approval_prompt WHERE id = ?", arguments: [id]) }
        #expect(truncated == true)
        try await rig.decide("allowOnce")
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.stillWaiting())
        try await rig.decide("deny")
        #expect(try await rig.settled() == "denied")
    }

    @Test func anAnswerAfterThePromptWasAlreadyAnsweredChangesNothing() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite)
        try await rig.decide("deny")
        #expect(try await rig.settled() == "denied")
        try await rig.decide("allowOnce")
        try await Task.sleep(for: .milliseconds(30))
        #expect(try await rig.state() == "denied")
    }

    @Test func aPromptAnsweredOnTheMacIsMarkedAnsweredOnMac() async throws {
        let rig = try Rig()
        try await rig.ask(risk: .reversibleWrite)
        #expect(rig.approver.answer(rig.promptID, .allowOnce, by: .notch) == .accepted)
        #expect(try await rig.settled() == "answeredOnMac")
    }
}
