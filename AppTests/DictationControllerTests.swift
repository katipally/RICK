@testable import Rick
import RHome
import ApplicationServices
import AppKit
import RComputer
import RStore
import XCTest

@MainActor
final class DictationControllerTests: XCTestCase {
    private struct Scripted: TextInserter {
        let outcome: InsertOutcome
        let log: Log
        let name: String
        func insert(_ text: String, into field: FocusedField) async -> InsertOutcome { log.add(name); return outcome }
    }
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }
    private func field(secure: Bool = false, app: String = "Notes") -> FocusedField {
        FocusedField(pid: 1, bundleID: "com.example.\(app)", appName: app, windowTitle: nil, isSecure: secure, element: nil)
    }

    func testKeyConflictIsRefusedBothWays() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-dict-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let core = RickCore(database: try RickDatabase.inMemory(), home: home)
        try core.setVoice(enabled: true, key: .option)
        XCTAssertThrowsError(try core.setDictation { $0.key = PushToTalkKey.option.rawValue })
        XCTAssertThrowsError(try core.setDictation { $0.key = PushToTalkKey.rightOption.rawValue })
        try core.setDictation { $0.key = PushToTalkKey.control.rawValue }
        XCTAssertThrowsError(try core.setVoice(enabled: true, key: .control))
    }

    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-dict-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        return (RickCore(database: try RickDatabase.inMemory(), home: home), root)
    }

    func testAHandEditedSettingsFileKeepsTalkingAndTurnsDictationOff() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try core.settingsFile.update { $0.voiceEnabled = true; $0.voiceKey = "control"; $0.dictation.enabled = true; $0.dictation.key = "control" }
        XCTAssertTrue(core.dictationKeyTaken)
        XCTAssertFalse(core.dictationInEffect.enabled)
        try core.settingsFile.update { $0.dictation.key = "fn" }
        XCTAssertTrue(core.dictationInEffect.enabled)
    }

    func testOnlyAVoiceSettingEditedOnDiskReappliesTheKeys() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        core.settingsFile.start()
        var applied = 0
        core.onVoiceChange = { applied += 1 }
        func edit(_ key: String, _ value: Any) throws {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: core.settingsFile.url)) as? [String: Any])
            json[key] = value
            try JSONSerialization.data(withJSONObject: json).write(to: core.settingsFile.url)
            core.settingsFile.reload()
        }
        try edit("approval_mode", "auto")
        XCTAssertEqual(applied, 0, "a settings edit that is not about voice must not cancel a live hold")
        try edit("voice_key", "fn")
        XCTAssertEqual(applied, 1)
    }

    private func rungs(_ log: Log, _ outcomes: InsertOutcome...) -> [any TextInserter] {
        outcomes.enumerated().map { Scripted(outcome: $1, log: log, name: ["ax", "paste", "type"][$0]) }
    }

    private func insert(_ rungs: [any TextInserter], before: String? = "abc", verify: Bool = false, shows: [String?] = []) async -> Insertion {
        let reads = Reads(shows)
        return await DictationController.insert("hi", into: field(), before: before, verify: verify, using: rungs, readBack: { reads.next() }, polls: 2, gap: .zero)
    }

    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [String?]
        init(_ values: [String?]) { queue = values }
        func next() -> String? { lock.withLock { queue.isEmpty ? nil : queue.removeFirst() } }
    }

    func testAHardErrorFallsThroughExactlyOnce() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .handed, .handed))
        XCTAssertEqual(result, .inserted(after: nil))
        XCTAssertEqual(log.all, ["ax", "paste"])
    }

    func testAnInsertionThatWentInNeverRunsAnotherInserter() async {
        let log = Log()
        _ = await insert(rungs(log, .handed, .handed, .handed))
        XCTAssertEqual(log.all, ["ax"])
    }

    func testEveryInserterIsTriedOnlyWhenEveryOneHitsAHardError() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .failed, .failed))
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(log.all, ["ax", "paste", "type"])
    }

    func testASlowAppThatAppliedTheTextButAnsweredWithAnErrorIsNotPastedInto() async {
        let log = Log()
        let result = await insert(rungs(log, .unsure, .handed, .handed), verify: true, shows: ["abc", "abchi"])
        XCTAssertEqual(result, .inserted(after: "abchi"))
        XCTAssertEqual(log.all, ["ax"], "the field showed the text on the second look, so no paste followed")
    }

    func testAnAmbiguousAnswerWhoseTextNeverShowsFallsThroughToThePaste() async {
        let log = Log()
        let result = await insert(rungs(log, .unsure, .handed), verify: true, shows: ["abc", "abc", "abc", "abchi"])
        XCTAssertEqual(result, .inserted(after: "abchi"))
        XCTAssertEqual(log.all, ["ax", "paste"])
    }

    func testAnAccessibilitySuccessIsVerifiedAndAFieldThatNeverShowsTheTextFallsThrough() async {
        let log = Log()
        let result = await insert(rungs(log, .handed, .handed, .handed), verify: true, shows: ["abc", "abc", "abc", "abc", "abc", "abc"])
        XCTAssertEqual(result, .failed, "a success that left the field unchanged, three times over, is a failure the person is told about")
        XCTAssertEqual(log.all, ["ax", "paste", "type"])
    }

    func testAFieldThatCannotBeReadBackNeverGetsTheTextTwice() async {
        let log = Log()
        let clean = await insert(rungs(log, .handed, .handed), before: nil, verify: false)
        XCTAssertEqual(clean, .inserted(after: nil))
        XCTAssertEqual(log.all, ["ax"])
        let again = Log()
        _ = await insert(rungs(again, .unsure, .handed), before: nil, verify: false)
        XCTAssertEqual(again.all, ["ax"], "with nothing to read back, an error may still have put the text in")
        let slow = Log()
        let stalled = await insert(rungs(slow, .handed, .handed), verify: true, shows: ["abc", nil])
        XCTAssertEqual(stalled, .inserted(after: nil))
        XCTAssertEqual(slow.all, ["ax"], "a read that timed out says nothing, so no paste follows")
    }

    func testAPartialRunIsReportedAsPartialAndNothingTriesToAddTheRest() async {
        let log = Log()
        let result = await insert(rungs(log, .failed, .failed, .partial(landed: 12, total: 40, reason: "The app lost the front")))
        XCTAssertEqual(result, .partial(landed: 12, total: 40, reason: "The app lost the front"))
        let after = Log()
        let first = await insert(rungs(after, .partial(landed: 3, total: 9, reason: nil), .handed))
        XCTAssertEqual(first, .partial(landed: 3, total: 9, reason: nil))
        XCTAssertEqual(after.all, ["ax"])
    }

    func testDictationDefaultsToOffWithNoKeyAndInstallsNoMonitor() throws {
        XCTAssertFalse(DictationSettings().enabled)
        XCTAssertEqual(DictationSettings().key, "")
        var current = DictationSettings()
        let controller = DictationController(settings: { current }, busy: { false }, sensitive: { _ in false }, makeEngine: { _ in fatalError("never listens") },
                                             notify: { _ in }, suggest: { _ in })
        controller.apply()
        XCTAssertFalse(controller.isInstalled)
        current.enabled = true
        controller.apply()
        XCTAssertFalse(controller.isInstalled, "enabled with no key still listens for nothing")
        current.key = "fn"
        controller.apply()
        XCTAssertTrue(controller.isInstalled)
        current.enabled = false
        controller.apply()
        XCTAssertFalse(controller.isInstalled)
    }

    func testDictationWithNoKeyIsOffInEffectEvenWhenSwitchedOn() throws {
        let (core, root) = try makeCore()
        defer { try? FileManager.default.removeItem(at: root) }
        try core.settingsFile.update { $0.dictation.enabled = true }
        XCTAssertNil(core.dictationKey)
        XCTAssertFalse(core.dictationInEffect.enabled)
    }

    func testWithoutAccessibilityTheKeyPressSaysSoAndNeverStartsListening() async throws {
        var told: [String] = []
        var asked = 0
        let controller = DictationController(settings: { DictationSettings() }, busy: { false }, sensitive: { _ in false }, makeEngine: { _ in fatalError("never listens") },
                                             notify: { told.append($0) }, suggest: { _ in }, inspect: { nil }, trusted: { asked += 1; return false })
        controller.flagsChanged(keyCode: 59, flags: [.control])
        XCTAssertEqual(told, ["Dictation needs Accessibility."])
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testWithAccessibilityTheKeyPressGoesOnToLookAtTheField() async throws {
        var told: [String] = []
        let controller = DictationController(settings: { DictationSettings() }, busy: { false }, sensitive: { _ in false }, makeEngine: { _ in fatalError("never listens") },
                                             notify: { told.append($0) }, suggest: { _ in }, inspect: { nil }, trusted: { true })
        controller.flagsChanged(keyCode: 59, flags: [.control])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(told, ["No text field is focused."])
    }

    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var flags: NSEvent.ModifierFlags = [.control]
        var current: NSEvent.ModifierFlags { get { lock.withLock { flags } } set { lock.withLock { flags = newValue } } }
    }

    private func listening(_ engine: FakeEngine, held: Held, told: Log = Log()) -> DictationController {
        DictationController(settings: { DictationSettings() }, busy: { false }, sensitive: { _ in false }, makeEngine: { _ in engine },
                            notify: { told.add($0) }, suggest: { _ in }, inspect: { FocusedField(pid: 1, bundleID: "com.example.Notes", appName: "Notes", windowTitle: nil, isSecure: false, element: nil) }, inserters: { _ in [] },
                            cleaner: { raw, _ in raw }, holdDelay: .milliseconds(20), pollInterval: .milliseconds(10),
                            heldModifiers: { held.current }, trusted: { true })
    }

    func testAMissedKeyUpEndsTheDictationThroughTheWatchdog() async {
        let (engine, held) = (FakeEngine(heard: "hi"), Held())
        let controller = listening(engine, held: held)
        controller.flagsChanged(keyCode: 59, flags: [.control])
        await eventually { controller.phase == .listening }
        held.current = []
        await eventually("the watchdog must end a hold whose key-up never arrived") { controller.phase == .idle && engine.stops >= 1 }
    }

    func testAPressNoFingerMadeIsEndedBeforeItListens() async {
        let (engine, held) = (FakeEngine(), Held())
        held.current = []
        let controller = listening(engine, held: held)
        controller.flagsChanged(keyCode: 59, flags: [.control])
        await eventually { controller.phase == .idle && engine.discards >= 1 }
        XCTAssertEqual(engine.starts, 0)
        XCTAssertFalse(controller.isRecording)
    }

    func testControlWithAnotherKeyNeverStartsCapture() async {
        let (engine, held) = (FakeEngine(), Held())
        let controller = listening(engine, held: held)
        controller.flagsChanged(keyCode: 56, flags: [.control, .shift])
        controller.flagsChanged(keyCode: 59, flags: [.control, .command])
        controller.flagsChanged(keyCode: 56, flags: [.control])
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(engine.aheads, 0)
        controller.flagsChanged(keyCode: 59, flags: [.control])
        controller.keyDown(keyCode: 8)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testNothingRestartsCaptureAfterAFinish() async {
        let (engine, held) = (FakeEngine(heard: "hi"), Held())
        let controller = listening(engine, held: held)
        controller.flagsChanged(keyCode: 59, flags: [.control])
        await eventually { controller.phase == .listening }
        controller.flagsChanged(keyCode: 59, flags: [])
        await eventually { controller.phase == .idle }
        let starts = engine.starts
        held.current = []
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(engine.starts, starts)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testRickOwnEventsAreRecognisedAndAUserKeyIsNot() throws {
        let own = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: true))
        own.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        XCTAssertTrue(RickInputTag.isOwn(own))
        XCTAssertFalse(RickInputTag.isOwn(nil))
    }

    func testNativeFieldsTryAccessibilityFirstAndEverythingElsePastes() {
        XCTAssertTrue(DictationController.ladder(native: true).map { "\(type(of: $0))" } == ["AccessibilityInserter", "PasteInserter", "TypingInserter"])
        XCTAssertTrue(DictationController.ladder(native: false).map { "\(type(of: $0))" } == ["PasteInserter", "TypingInserter"])
    }

    func testOnlyANativeTextRoleWithAnElementInsertsThroughAccessibility() {
        XCTAssertFalse(field().insertsNatively)
        var group = field()
        group.element = AXUIElementCreateApplication(1)
        group.role = "AXGroup"
        XCTAssertFalse(group.insertsNatively)
    }

    func testTheSameFieldSurvivesANewElementForItInTheSameWindow() {
        let window = AXUIElementCreateApplication(9)
        var before = field(), after = field()
        (before.element, before.role, before.window) = (AXUIElementCreateApplication(2), "AXTextArea", window)
        (after.element, after.role, after.window) = (AXUIElementCreateApplication(3), "AXTextArea", window)
        XCTAssertTrue(before.isSame(as: after))
        after.role = "AXGroup"
        XCTAssertFalse(before.isSame(as: after))
        after.role = "AXTextArea"
        after.window = AXUIElementCreateApplication(10)
        XCTAssertFalse(before.isSame(as: after))
        after.pid = 2
        after.window = window
        XCTAssertFalse(before.isSame(as: after))
    }

    func testSlowCleanupFallsBackToRawText() async {
        let started = ContinuousClock.now
        let text = await DictationController.prepared("um hello there", cleanup: true, screen: nil, dictionary: [], timeout: .milliseconds(50)) { _, _ in
            try? await Task.sleep(for: .seconds(5))
            return "Hello there."
        }
        XCTAssertEqual(text, "um hello there")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testFastCleanupIsUsedAndOffMeansUntouched() async {
        let cleaned = await DictationController.prepared("um hello", cleanup: true, screen: nil, dictionary: [], timeout: .seconds(2)) { _, _ in "Hello." }
        XCTAssertEqual(cleaned, "Hello.")
        let raw = await DictationController.prepared("um hello", cleanup: false, screen: nil, dictionary: [], timeout: .seconds(2)) { _, _ in "Hello." }
        XCTAssertEqual(raw, "um hello")
    }

    func testContextTermsNeedScreenAwareAndNeverReadSecureFields() {
        var recent = DictationVocabulary()
        recent.remember("ping Nadia")
        var reads = 0
        let read: (FocusedField) -> String? = { _ in reads += 1; return "talk to Omar" }
        var focused = field()
        focused.windowTitle = "Roadmap Review"
        XCTAssertEqual(DictationController.contextualStrings(for: focused, dictionary: ["Rick"], screenAware: false, recent: recent, read: read), ["Rick"])
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(DictationController.contextualStrings(for: field(secure: true), dictionary: ["Rick"], screenAware: true, recent: recent, read: read), ["Rick"])
        XCTAssertEqual(reads, 0)
        let terms = DictationController.contextualStrings(for: focused, dictionary: ["Rick"], screenAware: true, recent: recent, read: read)
        XCTAssertEqual(terms.first, "Rick")
        XCTAssertTrue(["Omar", "Roadmap", "Review", "Nadia"].allSatisfy(terms.contains))
    }

    func testSecureFieldsAndSensitiveAppsAreRefused() {
        XCTAssertNotNil(DictationController.refusal(for: nil, sensitive: false))
        XCTAssertNotNil(DictationController.refusal(for: field(secure: true), sensitive: false))
        XCTAssertNotNil(DictationController.refusal(for: field(app: "1Password"), sensitive: true))
        XCTAssertNil(DictationController.refusal(for: field(), sensitive: false))
    }

    func testLandedNeedsAChange() {
        XCTAssertFalse(DictationController.landed("hi", before: "abc", after: "abc"))
        XCTAssertTrue(DictationController.landed("hi", before: "abc", after: "abchi"))
        XCTAssertTrue(DictationController.landed("hi", before: nil, after: "Hi,"))
        XCTAssertTrue(DictationController.landed("hello", before: "a ", after: "a hello"))
        XCTAssertFalse(DictationController.landed("hello", before: "abc", after: "ab"))
    }

    func testKeyCodeIsReadOnlyFromKeyEvents() throws {
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertEqual(DictationController.keyCode(of: click), 0)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0x35))
        XCTAssertEqual(DictationController.keyCode(of: key), 0x35)
    }
}
