import AppKit
import Foundation
import Testing
@testable import RComputer
import RHome

private actor Steps {
    private(set) var kinds: [DemoStep.Kind] = []
    func add(_ kind: DemoStep.Kind) { kinds.append(kind) }
}

private let editor = DemoApp(name: "Notes", bundleID: "com.example.notes", pid: 100)
private let browser = DemoApp(name: "Safari", bundleID: "com.apple.Safari", pid: 200)
private let vault = DemoApp(name: "1Password", bundleID: "com.1password.1password", pid: 300)

private func press(_ text: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags = []) -> DemoRecorder.Raw {
    .key(DemoRecorder.Press(characters: text, base: text.lowercased(), code: code, flags: flags), nil)
}

private func keys(_ text: String, in app: DemoApp) -> [DemoRecorder.Raw] {
    text.map { .key(DemoRecorder.Press(characters: String($0), base: String($0).lowercased(), code: 0, flags: []), app) }
}

private func record(_ events: [DemoRecorder.Raw], focus: DemoFocus = DemoFocus(capturable: true, label: "Body"), address: String? = nil, hit: DemoHit = DemoHit(app: nil, landed: .nothing),
                    sensitive: [String] = [], gap: Duration = .zero) async -> [DemoStep.Kind] {
    let (stream, feed) = AsyncStream.makeStream(of: DemoRecorder.Raw.self)
    let steps = Steps()
    let reads = DemoReads(hit: { _ in hit }, focus: { focus }, pageAddress: { _ in address })
    let consumer = Task { await DemoRecorder.consume(stream, sensitive: SensitiveAppList(extra: sensitive), own: "com.katipally.rick", reads: reads) { await steps.add($0) } }
    for event in events {
        feed.yield(event)
        if gap > .zero { try? await Task.sleep(for: gap) }
    }
    feed.finish()
    await consumer.value
    return await steps.kinds
}

@Test func openingAnAppAndTypingInAPlainFieldAreRecordedInOrder() async {
    let steps = await record([.activated(editor)] + keys("hello", in: editor) + [.click(.zero, editor)])
    #expect(steps == [.open(app: "Notes"), .type(app: "Notes", text: "hello", field: "Body")])
}

@Test func aSecureFieldKeepsNoTextOnlyThatTypingHappened() async {
    let steps = await record([.activated(editor)] + keys("hunter2", in: editor), focus: DemoFocus(capturable: false, label: "Password"))
    #expect(steps == [.open(app: "Notes"), .uncaptured(app: "Notes", field: "Password")])
    #expect(!"\(steps)".contains("hunter2"))
}

@Test func anUnreadableFocusFailsClosedBecauseNothingIsKnownAboutTheField() async {
    let steps = await record(keys("secret words", in: editor), focus: DemoFocus(capturable: false, label: ""))
    #expect(steps == [.uncaptured(app: "Notes", field: "")])
}

@Test func typedTextThatLooksLikeAKeyOrCardIsReplacedByASecretStep() async {
    let token = "sk-abcdefghijklmnop1234567890"
    #expect(await record(keys(token, in: editor)) == [.secret(app: "Notes", field: "Body")])
    #expect(await record(keys("4111111111111111", in: editor)) == [.secret(app: "Notes", field: "Body")])
}

@Test func nothingIsRecordedInAPasswordManagerBankOrRicksOwnWindows() async {
    let own = DemoApp(name: "Rick", bundleID: "com.katipally.rick", pid: 1)
    let steps = await record([.activated(vault), .click(.zero, vault), .activated(own)] + keys("anything", in: vault) + keys("anything", in: own),
                             hit: DemoHit(app: vault, landed: .control(role: "button", title: "Unlock")))
    #expect(steps.isEmpty)
}

@Test func aBrowserPageThatIsUnknownOrSensitiveCapturesNoTyping() async {
    let unknown = await record([.activated(browser)] + keys("typed text", in: browser), address: nil)
    #expect(unknown == [.open(app: "Safari"), .uncaptured(app: "Safari", field: "Body")])

    let bank = await record([.activated(browser), .tick(browser)] + keys("typed text", in: browser), address: "https://www.chase.com", gap: .milliseconds(5))
    #expect(!bank.contains { if case .type = $0 { true } else { false } } && !"\(bank)".contains("typed"))
}

@Test func aBrowserPageOnAnOrdinarySiteCapturesTypingAndRecordsOnlySchemeAndHost() async {
    let steps = await record([.activated(browser), .tick(browser)] + keys("hello", in: browser), address: "https://example.com", gap: .milliseconds(5))
    #expect(steps.contains(.visit(app: "Safari", url: "https://example.com")))
    #expect(steps.contains(.type(app: "Safari", text: "hello", field: "Body")))
}

@Test func shortcutsAndSpecialKeysCloseTheTypedRunAndAreNamed() async {
    let steps = await record([.activated(editor)] + keys("ab", in: editor) + [.key(DemoRecorder.Press(characters: "c", base: "c", code: 8, flags: .command), editor),
                                                                           .key(DemoRecorder.Press(characters: "\r", base: "\r", code: 36, flags: []), editor)])
    #expect(steps == [.open(app: "Notes"), .type(app: "Notes", text: "ab", field: "Body"), .key(app: "Notes", combo: "⌘C"), .key(app: "Notes", combo: "Return")])
}

@Test func clicksAreNamedByRoleAndTitleAndMenusByTheirPath() async {
    let button = await record([.click(.zero, editor)], hit: DemoHit(app: editor, landed: .control(role: "button", title: "Save")))
    #expect(button == [.click(app: "Notes", role: "button", title: "Save")])
    let menu = await record([.click(.zero, editor)], hit: DemoHit(app: editor, landed: .menu(path: ["File", "Export"])))
    #expect(menu == [.menu(app: "Notes", path: ["File", "Export"])])
}

@Test func aClickOnARowIsNamedByTheRowsOwnTextNeverTheOutlineAroundIt() async {
    let chain: [(role: String, title: String?)] = [("AXWindow", "Downloads"), ("AXScrollArea", nil), ("AXOutline", "list view"), ("AXRow", nil), ("AXCell", nil), ("AXTextField", "report.pdf")]
    #expect(DemoAX.choose(chain)?.title == "report.pdf" && DemoAX.choose(chain)?.role == "AXTextField")
    #expect(DemoAX.choose(Array(chain.prefix(4))) == nil, "a container with no titled part inside is kept untitled, which replays as a handoff")
    let (stream, feed) = AsyncStream.makeStream(of: DemoRecorder.Raw.self)
    let steps = Steps()
    let reads = DemoReads(hit: { DemoHit(app: editor, landed: .control(role: "text field", title: $0.y < 10 ? "a.pdf" : "b.pdf")) }, focus: { DemoFocus(capturable: false, label: "") }, pageAddress: { _ in nil })
    let consumer = Task { await DemoRecorder.consume(stream, sensitive: SensitiveAppList(extra: []), own: "com.katipally.rick", reads: reads) { await steps.add($0) } }
    feed.yield(.click(CGPoint(x: 1, y: 5), editor)); feed.yield(.click(CGPoint(x: 1, y: 50), editor)); feed.finish()
    await consumer.value
    let kinds = await steps.kinds
    #expect(kinds == [.click(app: "Notes", role: "text field", title: "a.pdf"), .click(app: "Notes", role: "text field", title: "b.pdf")])
}

@Test func theDraftNeverCarriesTheTextOfASecretOrUncapturedStep() {
    let draft = DemoSkillDrafter.draft(from: [DemoStep(id: 1, kind: .secret(app: "Safari", field: "Password")), DemoStep(id: 2, kind: .uncaptured(app: "Safari", field: "Search")),
                                              DemoStep(id: 3, kind: .type(app: "Notes", text: "plain note", field: "Body"))])
    #expect(draft.instructions.contains("Do not type it") && draft.instructions.contains("was not captured") && draft.instructions.contains("plain note"))
}

@MainActor
@Test func stoppingWithNothingRecordingReturnsNoStepsAndCancelIsSafeAnytime() async {
    let recorder = DemoRecorder()
    #expect(await recorder.stop().isEmpty)
    recorder.cancel()
    recorder.cancel()
    #expect(!recorder.isRecording && recorder.steps.isEmpty)
}
