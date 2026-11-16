import ApplicationServices
import CoreGraphics
import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RComputer

private actor ToolProbe {
    var calls = 0
    func record() { calls += 1 }
}

@Generable private struct ProbeArguments { var request: String }
private struct LocalProbeTool: Tool {
    let name = "lookup_test_code"
    let description = "Look up the current test code. The code is available only from this tool."
    let probe: ToolProbe
    func call(arguments: ProbeArguments) async throws -> String {
        await probe.record()
        return "The current test code is RICK-LOCAL-7429."
    }
}

/// Exercises the same adapter/tool injection as chat, without controlling any app.
func checkAppleLocalToolCalling() async throws {
    let probe = ToolProbe()
    let model = FoundationChatModel(tools: [LocalProbeTool(probe: probe)])
    var text = ""
    for try await event in model.stream(ModelRequest(
        system: "Use lookup_test_code to retrieve the code requested by the user. Report the returned code exactly.",
        messages: [.user("Look up the current test code using lookup_test_code and tell me the result.")], maxTokens: 512)) {
        if case .textSnapshot(let snapshot) = event { text = snapshot }
    }
    #expect(await probe.calls > 0)
    #expect(text.contains("RICK-LOCAL-7429"))
}

// MARK: - Fake accessibility tree

final class FakeElement: UIElementRef, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: UINode
    private var _kids: [FakeElement]
    var links: [String: FakeElement] = [:]
    var attributes: [String: String] = [:]

    init(_ role: String, title: String = "", value: String = "", desc: String = "", subrole: String = "", enabled: Bool = true, _ kids: [FakeElement] = []) {
        _state = UINode(role: role, subrole: subrole, title: title, value: value, desc: desc, enabled: enabled)
        _kids = kids
    }
    var state: UINode { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }
    var kids: [FakeElement] { get { lock.withLock { _kids } } set { lock.withLock { _kids = newValue } } }

    func node() -> UINode { state }
    func children() -> [any UIElementRef] { kids }
    func related(_ attribute: String) -> (any UIElementRef)? { lock.withLock { links[attribute] } }
    func attribute(_ name: String) -> String? { lock.withLock { attributes[name] } }

    func firstMatching(_ test: (FakeElement) -> Bool) -> FakeElement? {
        if test(self) { return self }
        for kid in kids { if let hit = kid.firstMatching(test) { return hit } }
        return nil
    }
}

final class FakeBackend: ComputerBackend, @unchecked Sendable {
    var access = ComputerPermissions(accessibility: true, screenRecording: true)
    var running: [RunningApp]
    var roots: [pid_t: FakeElement]

    init(running: [RunningApp], roots: [pid_t: FakeElement]) { self.running = running; self.roots = roots }
    var permissions: ComputerPermissions { access }
    func apps() -> [RunningApp] { running }
    func root(pid: pid_t) -> any UIElementRef { roots[pid] ?? FakeElement(kAXApplicationRole) }
    func focused(pid: pid_t) -> (any UIElementRef)? { roots[pid]?.firstMatching { $0.state.focused } }
}

@Test func walkStopsAtItsBudget() {
    let big = FakeElement(kAXWindowRole, title: "Big", (0..<500).map { FakeElement(kAXButtonRole, title: "B\($0)") })
    var budget = WalkBudget(seconds: 5, maxNodes: 50)
    var visited = 0
    ElementSearch.walk(FakeElement(kAXApplicationRole, [big]), budget: &budget) { _, _, _ in visited += 1 }
    #expect(visited == 50 && budget.exhausted)
}

// MARK: - Safety

@Test func destructiveWordsAreRecognizedWithoutCaringAboutCaseAccentsOrLanguage() {
    for title in ["Delete", "REMOVE", "Send", "Pay now", "Buy", "Submit", "Quit Notes", "Erase All Content", "Deleting…",
                  "Supprimer", "Löschen", "Eliminar", "Enviar", "Beenden", "削除", "发送", "Send & Close"] {
        #expect(ComputerSafety.isDestructive(title), "\(title) should ask")
    }
    for title in ["Save", "Cancel", "Apply fixture", "Open", "Paint", "Done", "Reply", "Escape", ""] {
        #expect(!ComputerSafety.isDestructive(title), "\(title) should not ask")
    }
    #expect(ComputerSafety.isDestructiveChord("cmd+q"))
    #expect(ComputerSafety.isDestructiveChord("CMD+DELETE"))
    #expect(!ComputerSafety.isDestructiveChord("cmd+n"))
    #expect(!ComputerSafety.isDestructiveChord("q"))
    #expect(ComputerSafety.isPasswordLike(UINode(role: kAXTextFieldRole, title: "Mot de passe")))
    #expect(!ComputerSafety.isPasswordLike(UINode(role: kAXTextFieldRole, title: "Name")))
}

@Test func ordersMoneyAndTermsAskWhileOrdinaryWordsDoNot() {
    for title in ["Place Order", "Place your order", "Complete Order", "Order Now", "Checkout", "Sell", "Transfer funds", "Subscribe", "Accept Terms", "I Agree", "Agree and Continue", "Accept and Close"] {
        #expect(ComputerSafety.isDestructive(title), "\(title) should ask")
    }
    for title in ["Select", "Selection", "Order by name", "Accept", "Agree", "Reorder Tabs", "Terms"] {
        #expect(!ComputerSafety.isDestructive(title), "\(title) should not ask")
    }
    #expect(ComputerSafety.isGuardedLink(bundleID: "com.apple.mail", role: "AXLink") && ComputerSafety.isGuardedLink(bundleID: "com.apple.MobilesMS", role: "AXLink") && ComputerSafety.isGuardedLink(bundleID: "com.apple.Preview", role: "AXLink"))
    #expect(!ComputerSafety.isGuardedLink(bundleID: "com.apple.mail", role: "AXButton") && !ComputerSafety.isGuardedLink(bundleID: "com.google.Chrome", role: "AXLink"))
}

@Test func lookalikeWordsAndFoldersDoNotAskButTheRealActionsStillDo() {
    for title in ["Send to Back", "Send Backward", "Send Later", "Sender", "Sent", "Payload", "Payments", "Empty cell", "Trash", "Borrador", "Envoyés", "Posta inviata", "送信済みメール", "已发送"] {
        #expect(!ComputerSafety.isDestructive(title), "\(title) should not ask")
    }
    for title in ["Send", "Send Message", "Pay", "Pay $5", "Empty Trash", "Move to Trash", "Borrar", "Envoyer", "Invia", "Vaciar la papelera", "Papierkorb leeren", "移到废纸篓", "휴지통 비우기"] {
        #expect(ComputerSafety.isDestructive(title), "\(title) should ask")
    }
}

@Test func moreDestructiveWordsAndPlaceholderPasswords() {
    for title in ["Discard Changes", "Don't Save", "Don’t Save", "Empty Trash…", "ゴミ箱を空にする", "移到废纸篓", "Uninstall", "Shut Down…"] {
        #expect(ComputerSafety.isDestructive(title), "\(title) should ask")
    }
    #expect(ComputerSafety.isDestructiveChord("delete") && ComputerSafety.isDestructiveChord("cmd+shift+backspace"))
    #expect(ComputerSafety.isPasswordLike(UINode(role: kAXTextFieldRole, placeholder: "Enter password")))
    #expect(ComputerSafety.isShellApp("com.apple.Terminal") && ComputerSafety.isShellApp("dev.warp.Warp-Stable") && !ComputerSafety.isShellApp("com.apple.TextEdit"))
}

// MARK: - Bounded work

@Test func boundedGivesUpOnAHungCallAndCapsTheThreadsItCanPin() async throws {
    let release = DispatchSemaphore(value: 0)
    var results: [Int?] = []
    let pool = BoundedPool(limit: 3)
    for _ in 0..<pool.limit { results.append(try await bounded(0.05, pool: pool) { release.wait(); return 1 }) }
    #expect(results.allSatisfy { $0 == nil })
    let started = ContinuousClock.now
    #expect(try await bounded(5, pool: pool) { 2 } == nil, "no extra thread is started while the limit is stuck")
    #expect(ContinuousClock.now - started < .seconds(1))
    for _ in 0..<pool.limit { release.signal() }
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await bounded(1, pool: pool) { 3 } == 3)
    #expect(BoundedPool.shared.limit == 8)
}

@Test func boundedReturnsPromptlyWhenTheTaskIsCancelled() async throws {
    let release = DispatchSemaphore(value: 0)
    let started = ContinuousClock.now
    let task = Task { try await bounded(30) { release.wait(); return 1 } }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancellation must propagate") } catch { #expect(error is CancellationError) }
    #expect(ContinuousClock.now - started < .seconds(3))
    release.signal()
}
