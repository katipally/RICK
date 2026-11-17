import Foundation
import RHome
import Testing
@testable import RChat
import RTestSupport

@MainActor private final class Presenter: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

@MainActor private func settings(mode: ApprovalMode = .askOnce, alwaysAllow: [String] = []) throws -> ConfigFile<RickSettings> {
    let url = TestScratch.url("rick-sensitive-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try file.update { $0.approvalMode = mode; $0.alwaysAllow = alwaysAllow }
    return file
}

@MainActor struct AskEveryTimeTests {
    @Test func aRememberedKeyDoesNotCoverIt() async throws {
        let presenter = Presenter(.allowOnce)
        let key = "computer.sensitive#system@com.1password.1password"
        let approver = Approver(settings: try settings(mode: .askOnce, alwaysAllow: [key]), presenter: presenter, sessionPass: .declined)
        let ask = approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true)
        for _ in 0..<2 { #expect(await ApprovalScope.$current.withValue("com.1password.1password", operation: { await ask("Sensitive app: 1Password") })) }
        #expect(presenter.asked.count == 2 && presenter.asked.allSatisfy(\.askEveryTime))
    }

    @Test func anAlwaysAllowAnswerIsOnlyAllowOnceAndIsNotSaved() async throws {
        let presenter = Presenter(.alwaysAllow)
        let file = try settings()
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        let ask = approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true)
        for _ in 0..<2 { #expect(await ask("Sensitive app: 1Password")) }
        #expect(presenter.asked.count == 2 && file.value.alwaysAllow.isEmpty)
    }

    @Test func anUnattendedRunStillDeclinesIt() async throws {
        let approver = Approver(settings: try settings(mode: .askOnce), presenter: Presenter(.allowOnce), sessionPass: .declined)
        approver.setUnattended("routine-1", true)
        let ask = approver.approval(tool: "computer", action: "sensitive", risk: .system, askEveryTime: true, taskID: "routine-1")
        #expect(await !ask("Sensitive app: 1Password"))
    }

    @Test func theSensitiveAppsSettingIsReadLive() throws {
        let file = try settings()
        let approver = Approver(settings: file, presenter: Presenter(.allowOnce), sessionPass: .declined)
        #expect(approver.sensitiveApps.isEmpty)
        try file.update { $0.sensitiveApps = ["com.acme.books"] }
        #expect(approver.sensitiveApps == ["com.acme.books"])
    }
}

@MainActor struct AlwaysAskTests {
    private func approver(_ presenter: Presenter, mode: ApprovalMode = .auto, pass: SessionPass = .declined) throws -> Approver {
        Approver(settings: try settings(mode: mode), presenter: presenter, sessionPass: pass)
    }

    @Test func aCardShowsOnAutoAndUnderTheSessionPassForComputerAndApps() async throws {
        for pass in [SessionPass.declined, .granted] {
            for tool in ["computer", "apps", "files", "shell"] {
                let presenter = Presenter(.allowOnce)
                let ask = try approver(presenter, pass: pass).approval(tool: tool, action: "act", risk: .destructive, askEveryTime: true)
                #expect(await ApprovalScope.$alwaysAsk.withValue(true) { await ask("Payment step") })
                #expect(presenter.asked.count == 1 && presenter.asked[0].alwaysAsk && presenter.asked[0].askEveryTime, "\(tool) \(pass)")
            }
        }
    }

    @Test func aDestructiveAskWithoutItStaysSilentOnAuto() async throws {
        let presenter = Presenter(.allowOnce)
        let ask = try approver(presenter).approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true)
        #expect(await ask("Delete one file"))
        #expect(presenter.asked.isEmpty)
    }

    @Test func aRequestFlaggedAlwaysAskIsNeverAllowedWithoutACard() throws {
        let approver = try approver(Presenter(.allowOnce), pass: .granted)
        let request = ApprovalRequest(tool: "files", action: "trash", summary: "x", risk: .destructive, alwaysAsk: true)
        #expect(!approver.allowsWithoutCard(request) && request.askEveryTime)
        #expect(approver.allowsWithoutCard(ApprovalRequest(tool: "files", action: "trash", summary: "x", risk: .destructive)))
    }

    @Test func anUnattendedRunDeclinesIt() async throws {
        let presenter = Presenter(.allowOnce)
        let approver = try approver(presenter)
        approver.setUnattended("routine-2", true)
        let ask = approver.approval(tool: "apps", action: "act", risk: .destructive, askEveryTime: true, taskID: "routine-2")
        #expect(await !ApprovalScope.$alwaysAsk.withValue(true) { await ask("Quits Pages with unsaved changes") })
        #expect(presenter.asked.isEmpty)
    }
}
