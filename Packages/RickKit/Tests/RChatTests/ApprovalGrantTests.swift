import Foundation
import RHome
import Testing
@testable import RChat
import RTestSupport

@MainActor private final class Answering: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

@MainActor private func settings(alwaysAllow: [String] = []) throws -> ConfigFile<RickSettings> {
    let url = TestScratch.url("rick-grants-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try file.update { $0.approvalMode = .askOnce; $0.alwaysAllow = alwaysAllow }
    return file
}

private func shell(_ risk: Risk, shown: Risk? = nil, action: String = "run", task: TaskID? = nil) -> ApprovalRequest {
    ApprovalRequest(tool: "shell", action: action, summary: "Run it", risk: risk, taskID: task, shownRisk: shown)
}

private let ls = shell(.system, shown: .read), write = shell(.system), rm = shell(.destructive)

@MainActor
struct ApprovalGrantTests {
    @Test func aGrantCoversOnlyRequestsNoRiskierThanTheOneItWasGivenOn() throws {
        let grant = try #require(ApprovalGrant(for: ls, lifetime: .until(.now.addingTimeInterval(3_600)), source: "card"))
        #expect(grant.ceiling == .read)
        #expect(grant.covers(ls) && !grant.covers(write) && !grant.covers(rm))
        let wide = try #require(ApprovalGrant(for: rm, lifetime: .thisTask, source: "card"))
        #expect(wide.covers(ls) && wide.covers(rm) && !wide.covers(write), "a destructive ceiling sits below system")
    }

    @Test func aFileGrantCoversItsFolderTreeAndNothingNextToIt() throws {
        func write(_ path: String) -> ApprovalRequest { ApprovalRequest(tool: "files", action: "write", summary: "Write", risk: .reversibleWrite, scope: path) }
        let grant = try #require(ApprovalGrant(for: write("/Users/me/Desktop"), lifetime: .until(.now.addingTimeInterval(3_600)), source: "card"))
        #expect(grant.paths == ["/Users/me/Desktop"])
        #expect(grant.covers(write("/Users/me/Desktop")) && grant.covers(write("/Users/me/Desktop/sub/deep")))
        #expect(!grant.covers(write("/Users/me/Documents")) && !grant.covers(write("/Users/me/DesktopX")))
        #expect(grant.covers(write("/Users/me/Desktop/sub/../sub2")) && !grant.covers(write("/Users/me/Desktop/../Documents")))
        #expect(!grant.covers(ApprovalRequest(tool: "files", action: "write", summary: "Write", risk: .reversibleWrite)))
    }

    @Test func alwaysAllowOnAReadOnlyShellCardCoversOnlyReadOnlyShell() async throws {
        let presenter = Answering(.deny)
        let approver = Approver(settings: try settings(alwaysAllow: ["shell.run#read"]), presenter: presenter, sessionPass: .declined)
        try await approver.authorize(ls)
        #expect(presenter.asked.isEmpty)
        await #expect(throws: ChatError.self) { try await approver.authorize(write) }
        await #expect(throws: ChatError.self) { try await approver.authorize(rm) }
        #expect(presenter.asked.map(\.key) == ["shell.run#system", "shell.run#destructive"])
    }

    @Test func anHourForLsNeverCoversRmAndTheCardGrantIsRememberedWithItsCeiling() async throws {
        let presenter = Answering(.allowHour)
        let approver = Approver(settings: try settings(), presenter: presenter, sessionPass: .declined)
        try await approver.authorize(ls)
        try await approver.authorize(ls)
        #expect(presenter.asked.count == 1)
        presenter.decision = .deny
        await #expect(throws: ChatError.self) { try await approver.authorize(rm) }
        #expect(presenter.asked.count == 2 && approver.standingGrants.map(\.ceiling) == [.read])
    }

    @Test func aChatShellGrantNeverCoversACodingAgentsShell() async throws {
        let presenter = Answering(.allowHour)
        let approver = Approver(settings: try settings(), presenter: presenter, sessionPass: .declined)
        try await approver.authorize(shell(.system))
        presenter.decision = .deny
        await #expect(throws: ChatError.self) { try await approver.authorize(shell(.system, action: "agent")) }
        #expect(presenter.asked.map(\.action) == ["run", "agent"])
    }

    @Test func lifetimesEndWhenTheirRuleSays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), make = { (life: ApprovalGrant.Lifetime) in ApprovalGrant(tool: "t", action: "a", lifetime: life, createdAt: now, source: "card") }
        #expect(!make(.once).isLive(at: now))
        #expect(make(.thisTask).isLive(at: now.addingTimeInterval(ApprovalGrant.taskLimit - 1)) && !make(.thisTask).isLive(at: now.addingTimeInterval(ApprovalGrant.taskLimit)))
        #expect(make(.thisRoutine("r_1")).isLive(at: now.addingTimeInterval(10 * ApprovalGrant.taskLimit)))
        let hour = make(.until(now.addingTimeInterval(ApprovalGrant.hour)))
        #expect(hour.isLive(at: now.addingTimeInterval(ApprovalGrant.hour - 1)) && !hour.isLive(at: now.addingTimeInterval(ApprovalGrant.hour)))
    }

    @Test func theGrantsFileKeepsOnlyLiveHourGrantsAndReadsTheOldFormatAsReversible() async throws {
        let url = TestScratch.url("rick-grants-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let live = ApprovalGrant(tool: "files", action: "write", ceiling: .system, lifetime: .until(.now.addingTimeInterval(1_800)), source: "card")
        let gone = ApprovalGrant(tool: "files", action: "move", lifetime: .until(.now.addingTimeInterval(-5)), source: "card")
        let task = ApprovalGrant(tool: "files", action: "trash", lifetime: .thisTask, source: "card")
        let retired = ApprovalGrant(tool: "computer", action: "real", lifetime: .until(.now.addingTimeInterval(1_800)), source: "card")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var rows = try #require(try JSONSerialization.jsonObject(with: encoder.encode([live, gone, task, retired])) as? [[String: Any]])
        let kept = rows[0]["ceiling"] as? String
        rows[0]["ceiling"] = nil
        try JSONSerialization.data(withJSONObject: rows).write(to: url)
        #expect(kept == "system")
        let approver = Approver(settings: try settings(), presenter: Answering(.deny), sessionPass: .declined)
        approver.keepGrants(in: url)
        let loaded = approver.standingGrants
        #expect(loaded.map(\.key) == ["files.write"] && loaded[0].ceiling == .reversibleWrite)
        #expect(!loaded[0].covers(ApprovalRequest(tool: "files", action: "write", summary: "x", risk: .destructive)))
        #expect(loaded[0].covers(ApprovalRequest(tool: "files", action: "write", summary: "x", risk: .reversibleWrite)))
    }

    @Test func endingATaskClearsWhatItWasRefused() async throws {
        let approver = Approver(settings: try settings(), presenter: Answering(.deny), sessionPass: .declined)
        approver.bindRoutine("t1", routine: "r_1", grants: []) { _ in }
        approver.setUnattended("t1", true)
        await #expect(throws: ChatError.self) { try await approver.authorize(shell(.destructive, task: "t1")) }
        #expect(approver.refusals(of: "t1").count == 1)
        let blocked = try #require(approver.blockedGrants(of: "t1").first)
        #expect(blocked.grant.ceiling == .destructive)
        approver.endTask("t1")
        #expect(approver.refusals(of: "t1").isEmpty && approver.blockedGrants(of: "t1").isEmpty)
    }
}
