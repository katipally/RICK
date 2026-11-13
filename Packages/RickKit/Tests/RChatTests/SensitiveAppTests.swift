import Foundation
import RHome
import Testing
@testable import RChat

@MainActor private final class Presenter: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

@MainActor private func settings(mode: ApprovalMode = .askOnce, alwaysAllow: [String] = []) throws -> ConfigFile<RickSettings> {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-sensitive-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try file.update { $0.approvalMode = mode; $0.alwaysAllow = alwaysAllow }
    return file
}

@MainActor struct AskEveryTimeTests {
    @Test func autoModeAndARememberedKeyDoNotCoverIt() async throws {
        let presenter = Presenter(.allowOnce)
        let key = "computer.sensitive#system@com.1password.1password"
        let approver = Approver(settings: try settings(mode: .auto, alwaysAllow: [key]), presenter: presenter, sessionPass: .declined)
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
