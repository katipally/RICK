import Foundation
import RHome
import Testing
@testable import RChat
@testable import RComputer

@MainActor private final class AnsweringPresenter: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

@MainActor private func settings(alwaysAllow: [String] = [], mode: ApprovalMode = .askOnce) throws -> ConfigFile<RickSettings> {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-approver-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    if !alwaysAllow.isEmpty { try file.update { $0.alwaysAllow = alwaysAllow } }
    if mode != .askOnce { try file.update { $0.approvalMode = mode } }
    return file
}

@MainActor
struct ApproverPolicyTests {
    @Test func aRememberedAppSurvivesANewAppConsentAndAnotherAppStillAsks() async throws {
        let file = try settings()
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approver = Approver(settings: file, presenter: presenter)
        func consent() -> AppConsent {
            AppConsent(approveApp: approver.approval(tool: "computer", action: "app", risk: .system), approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive))
        }
        try await consent().authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent().authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent().authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
        try await consent().authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
        try await consent().authorizeApp(bundleID: "com.t.beta", appName: "Beta", action: "click")
        #expect(presenter.asked.map(\.key) == ["computer.app#system@com.t.alpha", "computer.act#destructive@com.t.alpha", "computer.app#system@com.t.beta"])
    }
}

@MainActor
struct AppGrantsTests {
    private func consent(_ asked: AskCounter, _ grants: AppGrants) -> AppConsent {
        AppConsent(approveApp: { _ in asked.count += 1; return true }, approveAction: { _ in asked.count += 1; return true },
                   approveSensitive: { _ in asked.count += 1; return true }, sensitiveIDs: { ["com.t.bank"] }, grants: grants)
    }

    @MainActor final class AskCounter { var count = 0 }

    @Test func appsApprovedInOneTurnAreNotAskedAgainByAnotherTurnSharingTheGrants() async throws {
        let asked = AskCounter(), grants = AppGrants()
        try await consent(asked, grants).authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent(asked, grants).authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent(asked, grants).authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        #expect(asked.count == 1)
        try await consent(asked, grants).authorizeApp(bundleID: "com.t.beta", appName: "Beta", action: "click")
        #expect(asked.count == 2, "another app still asks")
    }

    @Test func destructiveAndSensitiveActionsStillAskEveryTimeWithSharedGrants() async throws {
        let asked = AskCounter(), grants = AppGrants()
        for _ in 0..<2 { try await consent(asked, grants).authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete") }
        for _ in 0..<2 { try await consent(asked, grants).authorizeApp(bundleID: "com.t.bank", appName: "Bank", action: "click") }
        #expect(asked.count == 4)
    }

    @Test func turnsWithoutSharedGrantsAskAgain() async throws {
        let asked = AskCounter()
        try await consent(asked, AppGrants()).authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent(asked, AppGrants()).authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        #expect(asked.count == 2)
    }
}
