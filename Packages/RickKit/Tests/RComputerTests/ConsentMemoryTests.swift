import Foundation
import RHome
import Testing
@testable import RChat
@testable import RComputer
import RTestSupport

@MainActor private final class AnsweringPresenter: ApprovalPresenter {
    var decision: ApprovalDecision
    private(set) var asked: [ApprovalRequest] = []
    init(_ decision: ApprovalDecision) { self.decision = decision }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { asked.append(request); return decision }
}

/// Holds only the session pass card until released; every other card is allowed at once.
@MainActor private final class SlowPresenter: ApprovalPresenter {
    private(set) var passCards = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        if request.key == "session.pass" {
            passCards += 1
            await withCheckedContinuation { held.append($0) }
        }
        return .allowOnce
    }
    func release() { held.forEach { $0.resume() }; held = [] }
}

/// Approves the plain cards that must come before the pass is offered, then one more that gets the offer.
@MainActor private func earnPass(_ approver: Approver) async throws {
    for index in 0...Approver.passOfferAfter { try await approver.authorize(ApprovalRequest(tool: "mail", action: "send\(index)", summary: "x", risk: .externalEffect)) }
}

@MainActor private func settings(alwaysAllow: [String] = [], mode: ApprovalMode = .askOnce) throws -> ConfigFile<RickSettings> {
    let url = TestScratch.url("rick-approver-\(UUID().uuidString).json")
    let file = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    if !alwaysAllow.isEmpty { try file.update { $0.alwaysAllow = alwaysAllow } }
    try file.update { $0.approvalMode = mode }
    return file
}

@MainActor
struct ApproverPolicyTests {
    @Test func aDestructiveActionAsksEveryTimeEvenAfterAlwaysAllowAndInAutoMode() async throws {
        let file = try settings()
        try file.update { $0.appControl = true }
        let presenter = AnsweringPresenter(.alwaysAllow)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        func consent() -> AppConsent {
            AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true),
                       controlOn: { approver.appControl })
        }
        try await consent().authorizeApp(bundleID: "com.t.alpha", appName: "Alpha", action: "click")
        try await consent().authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
        try await consent().authorize(bundleID: "com.t.alpha", appName: "Alpha", action: "click Delete", destructiveTarget: "Delete")
        try await consent().authorize(bundleID: "com.t.beta", appName: "Beta", action: "click Delete", destructiveTarget: "Delete")
        #expect(presenter.asked.map(\.key) == ["computer.act#destructive@com.t.alpha", "computer.act#destructive@com.t.alpha", "computer.act#destructive@com.t.beta"])
        #expect(file.value.alwaysAllow.isEmpty && presenter.asked.allSatisfy(\.askEveryTime))
    }

    @Test func askOnceModeAsksForADestructiveAppAction() async throws {
        let file = try settings(mode: .askOnce)
        try file.update { $0.appControl = true }
        let presenter = AnsweringPresenter(.allowHour)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        for _ in 0..<2 { try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "Delete x", preview: "rm x", approver: approver, taskID: TaskID()) }
        #expect(presenter.asked.map(\.key) == ["apps.act#destructive@com.t.a", "apps.act#destructive@com.t.a"])
        #expect(presenter.asked[0].summary == "Delete x\n\nrm x")
    }

    @Test func autoModeDoesNotAskForADestructiveAppActionButStillAsksForAPasswordManager() async throws {
        let file = try settings(mode: .auto)
        try file.update { $0.appControl = true }
        let presenter = AnsweringPresenter(.deny)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "Delete x", approver: approver, taskID: TaskID())
        #expect(presenter.asked.isEmpty)
        await #expect(throws: ChatError.self) { try await AppControlGate.authorize(bundleID: "com.1password.1password", appName: "1Password", risk: .write, summary: "Open vault", approver: approver, taskID: TaskID()) }
        #expect(presenter.asked.count == 1 && presenter.asked[0].alwaysAsk)
    }

    @Test func neverOnARememberedKeyDeclinesWithoutACard() async throws {
        let file = try settings()
        try file.update { $0.neverAllow = ["computer.real#system@com.t.a"] }
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        await #expect(throws: ChatError.self) { try await approver.authorize(ApprovalRequest(tool: "computer", action: "real", summary: "x", scope: "com.t.a")) }
        #expect(presenter.asked.isEmpty)
        #expect(!approver.allowsWithoutCard(ApprovalRequest(tool: "computer", action: "real", summary: "x", scope: "com.t.a")))
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .read, summary: "x", approver: approver)
        #expect(presenter.asked.isEmpty)
    }

    @Test func aNeverAnswerIsRememberedAndThenDeclinesWithoutAsking() async throws {
        let file = try settings()
        let presenter = AnsweringPresenter(.denyAlways)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        let request = ApprovalRequest(tool: "computer", action: "real", summary: "x", scope: "com.t.a")
        await #expect(throws: ChatError.self) { try await approver.authorize(request) }
        await #expect(throws: ChatError.self) { try await approver.authorize(request) }
        #expect(presenter.asked.count == 1 && file.value.neverAllow == [request.key])
    }
}

@MainActor
struct AppControlGateTests {
    @MainActor private final class World {
        var on: Bool
        var answer = true
        var action = 0, sensitive = 0
        init(on: Bool) { self.on = on }
        func gate() -> AppControlGate {
            AppControlGate(isOn: { self.on }, approveAction: { _ in self.action += 1; return self.answer },
                           approveSensitive: { _ in self.sensitive += 1; return self.answer }, sensitiveIDs: { ["com.t.bank"] })
        }
    }

    @Test func offRefusesEveryNeedWithoutACard() async {
        let world = World(on: false), gate = world.gate()
        for risk in [AppControlRisk.read, .write, .destructive] {
            await #expect(throws: ChatError.self) { try await gate.authorize(bundleID: "com.t.alpha", appName: "Alpha", risk: risk, summary: "x") }
        }
        await #expect(throws: ChatError.self) { try await gate.authorize(bundleID: "com.t.bank", appName: "Bank", risk: .read, summary: "x") }
        #expect(!world.on && world.action == 0 && world.sensitive == 0)
    }

    @Test func onNeverAsksForReadsAndWrites() async throws {
        let world = World(on: true)
        try await world.gate().authorize(bundleID: "com.t.alpha", appName: "Alpha", risk: .write, summary: "write")
        #expect(world.action + world.sensitive == 0)
    }

    @Test func destructiveAndSensitiveAlwaysAskEvenWhenOn() async throws {
        let world = World(on: true), gate = world.gate()
        for _ in 0..<2 { try await gate.authorize(bundleID: "com.t.alpha", appName: "Alpha", risk: .destructive, summary: "delete") }
        for _ in 0..<2 { try await gate.authorize(bundleID: "com.t.bank", appName: "Bank", risk: .read, summary: "look") }
        #expect(world.action == 2 && world.sensitive == 2)
    }

    @Test func aDeniedSensitiveCardRefuses() async {
        let world = World(on: true)
        world.answer = false
        await #expect(throws: ChatError.self) { try await world.gate().authorize(bundleID: "com.t.bank", appName: "Bank", risk: .write, summary: "tap") }
    }

    @Test func theSessionPassCoversDestructiveButNotAPasswordManagerAndTheSwitchStillRefuses() async throws {
        let file = try settings()
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: file, presenter: presenter)
        try await earnPass(approver)
        let cards = presenter.asked.count
        #expect(presenter.asked.filter { $0.key == "session.pass" }.count == 1 && approver.sessionPass == .granted)
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "x", approver: approver)
        #expect(presenter.asked.count == cards)
        try await AppControlGate.authorize(bundleID: "com.1password.1password", appName: "1Password", risk: .write, summary: "x", approver: approver)
        #expect(presenter.asked.count == cards + 1)
        try file.update { $0.appControl = false }
        await #expect(throws: ChatError.self) { try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .read, summary: "x", approver: approver) }
        #expect(presenter.asked.count == cards + 1)
    }

    @Test func gatesOverOneApproverShareOneSessionPassCard() async throws {
        let presenter = SlowPresenter()
        let approver = Approver(settings: try settings(), presenter: presenter, timeout: .seconds(20))
        for index in 0..<Approver.passOfferAfter { try await approver.authorize(ApprovalRequest(tool: "mail", action: "send\(index)", summary: "x", risk: .externalEffect)) }
        async let a = approver.authorize(ApprovalRequest(tool: "mail", action: "a", summary: "a", risk: .externalEffect))
        async let b = approver.authorize(ApprovalRequest(tool: "mail", action: "b", summary: "b", risk: .externalEffect, caller: "task"))
        for _ in 0..<1000 where presenter.passCards == 0 { try await Task.sleep(for: .milliseconds(10)) }
        presenter.release()
        _ = try await (a, b)
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "a", approver: approver)
        #expect(presenter.passCards == 1 && approver.sessionPass == .granted)
    }

    @Test func anUnattendedRunIsDeclinedWithoutThePassAndAllowedWithIt() async throws {
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: try settings(), presenter: presenter)
        let unattendedTask = TaskID()
        approver.setUnattended(unattendedTask, true)
        await #expect(throws: ChatError.self) { try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "x", approver: approver, taskID: unattendedTask) }
        #expect(presenter.asked.isEmpty && approver.sessionPass == .notAsked)
        try await earnPass(approver)
        let cards = presenter.asked.count
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "x", approver: approver)
        try await AppControlGate.authorize(bundleID: "com.t.a", appName: "A", risk: .destructive, summary: "x", approver: approver, taskID: unattendedTask)
        #expect(presenter.asked.filter { $0.key == "session.pass" }.count == 1 && presenter.asked.count == cards)
    }
}

@MainActor
struct AlwaysAskGateTests {
    private func run(_ bundleID: String, _ name: String, payment: Bool = false, quits: Bool = false, unsaved: Int = 0, mode: ApprovalMode = .auto, pass: SessionPass = .granted) async throws -> [ApprovalRequest] {
        let file = try settings(mode: mode)
        try file.update { $0.appControl = true }
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: pass)
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true), controlOn: { true }, unsavedWindows: { _ in unsaved })
        try await consent.authorize(bundleID: bundleID, appName: name, action: "click", destructiveTarget: payment || quits ? "x" : nil, payment: payment, quits: quits)
        return presenter.asked
    }

    @Test func aPaymentStepAsksOnAutoAndUnderThePass() async throws {
        let asked = try await run("com.t.shop", "Shop", payment: true)
        #expect(asked.count == 1 && asked[0].alwaysAsk && asked[0].summary.contains("Payment step"))
    }

    @Test func aPasswordManagerAndABankAskOnAuto() async throws {
        for (id, name) in [("com.1password.1password", "1Password"), ("com.bitwarden.desktop", "Bitwarden"), ("com.apple.keychainaccess", "Keychain Access"), ("com.apple.Passwords", "Passwords"), ("com.t.chase", "Chase Bank")] {
            let asked = try await run(id, name)
            #expect(asked.count == 1 && asked[0].alwaysAsk, "\(name)")
        }
    }

    @Test func quittingAnAppAsksOnlyWhenItHasUnsavedWork() async throws {
        let unsaved = try await run("com.t.edit", "Edit", quits: true, unsaved: 2)
        #expect(unsaved.count == 1 && unsaved[0].alwaysAsk && unsaved[0].summary.contains("unsaved"))
        #expect(try await run("com.t.edit", "Edit", quits: true, unsaved: 0).isEmpty)
    }

    @Test func aPlainDestructiveClickStaysSilentOnAuto() async throws {
        let file = try settings(mode: .auto)
        try file.update { $0.appControl = true }
        let presenter = AnsweringPresenter(.allowOnce)
        let approver = Approver(settings: file, presenter: presenter, sessionPass: .declined)
        let consent = AppConsent(approveAction: approver.approval(tool: "computer", action: "act", risk: .destructive, askEveryTime: true), controlOn: { true })
        try await consent.authorize(bundleID: "com.t.mail", appName: "Mail", action: "click Send", destructiveTarget: "Send")
        #expect(presenter.asked.isEmpty)
    }

    @Test func paymentWordingCoversConfirmDonateBookBidAndUpgradeWithoutCatchingLookalikes() {
        for label in ["Confirm payment", "Make payment", "Payment", "Submit order", "Submit Your Order", "Donate", "Donate $5", "Book now", "Reserve", "Place bid", "Upgrade", "Subscribe", "Complete purchase", "Zahlung bestätigen", "Faire un don", "Réserver", "Pagamento", "Jetzt buchen", "寄付する"] {
            #expect(ComputerSafety.isPayment([label]), "\(label)")
        }
        for label in ["Bookmarks", "Reserved word", "Facebook now", "Reservations list", "Upgrades available soon", "Order history", "Submit feedback", "Notebook now"] {
            #expect(!ComputerSafety.isPayment([label]), "\(label)")
        }
    }

    @Test func paymentAndQuitWordingIsNarrowerThanDestructive() {
        #expect(ComputerSafety.isPayment(["Place Order"]) && ComputerSafety.isPayment(["Pay now"]) && ComputerSafety.isPayment(["Subscribe"]) && ComputerSafety.isPayment(["Send money"]))
        #expect(!ComputerSafety.isPayment(["Send"]) && !ComputerSafety.isPayment(["Transfer files"]) && !ComputerSafety.isPayment(["Payload"]))
        #expect(ComputerSafety.isQuit(["Quit Pages"]) && ComputerSafety.isQuitChord("CMD+Q") && !ComputerSafety.isQuit(["Delete"]))
    }
}
