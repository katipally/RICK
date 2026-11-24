@testable import Rick
import AppKit
import RComputer
import RHome
import RStore
import XCTest

@MainActor
final class PushToTalkMonitorTests: XCTestCase {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var passes = 0
        private(set) var delays: [Duration] = []
        func open() { lock.withLock { isOpen = true } }
        /// Lets the next sleep through and holds the ones after it, to stop a press between its grace and its hold delay.
        func pass() { lock.withLock { passes += 1 } }
        func wait(_ delay: Duration) async throws {
            lock.withLock { delays.append(delay) }
            while !lock.withLock({ admits() }) { try await Task.sleep(for: .milliseconds(1)) }
        }
        private func admits() -> Bool {
            if isOpen { return true }
            guard passes > 0 else { return false }
            passes -= 1
            return true
        }
    }
    private final class Keys: @unchecked Sendable {
        private let lock = NSLock()
        private var flags: NSEvent.ModifierFlags = [.option]
        private var downs: UInt32 = 0
        var current: NSEvent.ModifierFlags { get { lock.withLock { flags } } set { lock.withLock { flags = newValue } } }
        var keyDowns: UInt32 { get { lock.withLock { downs } } set { lock.withLock { downs = newValue } } }
    }

    private var engine = FakeEngine(heard: "hello")
    private var sent: [String] = []
    private let gate = Gate()
    private let keys = Keys()
    private var voice: VoiceController!
    private var monitor: PushToTalkMonitor!

    override func setUp() async throws {
        voice = VoiceController(makeEngine: { [unowned self] in engine },
                                send: { [unowned self] in sent.append($0); return true }, noticeDuration: .milliseconds(40))
        monitor = PushToTalkMonitor(voice: voice, pollInterval: .milliseconds(10),
                                    sleep: { [gate] in try await gate.wait($0) }, heldModifiers: { [keys] in keys.current }, keyDownCount: { [keys] in keys.keyDowns })
        monitor.apply(enabled: false, key: .option)
    }

    private func holdUntilListening() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.open()
        await eventually { voice.phase == .preparing }
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(40)) }

    func testReinstallNeverDropsAHoldInProgress() async {
        monitor.apply(enabled: true, key: .option)
        await holdUntilListening()
        monitor.reinstall()
        XCTAssertEqual(voice.phase, .listening)
        monitor.flagsChanged(keyCode: 58, flags: [])
        monitor.apply(enabled: false, key: .option)
    }

    func testAClickListensAtOnceWarmsLikeAPressAndRunsUntilStopped() async {
        var presses = 0
        monitor.onPress = { presses += 1 }
        monitor.startByClick()
        XCTAssertEqual(presses, 1)
        await eventually { voice.phase == .preparing }
        XCTAssertTrue(gate.delays.isEmpty, "a click never waits out the hold delay")
        XCTAssertEqual(voice.source, .click)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        XCTAssertEqual(voice.phase, .listening, "the talk key neither joins nor ends a click session")
        XCTAssertEqual(engine.aheads, 0)
        voice.finish()
        await eventually { sent == ["hello"] }
    }

    func testAClickDuringAKeyHoldDoesNotStartASecondSession() async {
        var presses = 0
        monitor.onPress = { presses += 1 }
        await holdUntilListening()
        monitor.startByClick()
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(voice.source, .hold)
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
    }

    func testThresholdIsTwoHundredMilliseconds() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.open()
        let grace = PushToTalkMonitor.listenAheadGrace
        await eventually { gate.delays == [grace, .milliseconds(200) - grace] }
        monitor.flagsChanged(keyCode: 58, flags: [])
    }

    func testTheMicrophoneOpensAfterTheGraceAndAHoldKeepsThatEngine() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        XCTAssertEqual(engine.aheads, 0, "the bare press opens nothing")
        gate.pass()
        await eventually { engine.aheads == 1 }
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        gate.open()
        await eventually { voice.phase == .preparing }
        XCTAssertEqual(engine.aheads, 1)
        XCTAssertEqual(engine.starts, 1)
        XCTAssertEqual(engine.discards, 0, "a confirmed hold keeps what was heard from the press")
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
    }

    func testCommandJoiningWithinTheGraceNeverOpensTheMicrophone() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 55, flags: [.option, .command])
        gate.open()
        await settle()
        XCTAssertEqual(engine.aheads, 0)
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
    }

    func testOptionPressedWithCommandAlreadyDownOpensNothing() async {
        keys.current = [.option, .command]
        monitor.flagsChanged(keyCode: 58, flags: [.option, .command])
        gate.open()
        await settle()
        XCTAssertEqual(engine.aheads, 0)
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(gate.delays.isEmpty)
    }

    func testACommandThatLandsAfterTheGraceIsCaughtFromTheLiveModifierState() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.pass()
        await eventually { engine.aheads == 1 }
        keys.current = [.option, .command]
        gate.open()
        await eventually { engine.discards == 1 }
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
    }

    func testASwallowedKeyHeldPastTheThresholdNeverListens() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.pass()
        await eventually { engine.aheads == 1 }
        keys.keyDowns += 1
        gate.open()
        await eventually { engine.discards == 1 }
        await settle()
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(sent.isEmpty)
    }

    func testTheBarePressWarmsTheSpeechOutputOnceTheKeyHasStoodAlone() async {
        var presses = 0
        monitor.onPress = { presses += 1 }
        monitor.flagsChanged(keyCode: 58, flags: .option)
        XCTAssertEqual(presses, 0)
        gate.pass()
        await eventually { presses == 1 }
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 58, flags: [])
    }

    func testATapInsideTheGraceOpensNothingAndNeverStartsATurn() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        gate.open()
        await settle()
        XCTAssertEqual(engine.aheads, 0)
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAQuickTapNeverLatchesTheMicrophoneOn() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        gate.open()
        await settle()
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(sent.isEmpty)
    }

    func testACleanTapCallsOnTapOnceAndNeverListens() async {
        var taps = 0
        monitor.onTap = { taps += 1 }
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        gate.open()
        await settle()
        XCTAssertEqual(taps, 1)
        XCTAssertEqual(engine.starts, 0, "a tap never starts listening")
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 56, flags: [])
        XCTAssertEqual(taps, 1, "letting go of another modifier is not a tap")
    }

    func testATapWithAnyOtherKeyClickOrModifierIsNotATap() async {
        var taps = 0
        monitor.onTap = { taps += 1 }
        monitor.flagsChanged(keyCode: 58, flags: .option)
        XCTAssertFalse(monitor.keyDown(keyCode: 8))
        monitor.flagsChanged(keyCode: 58, flags: [])
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.route(type: .leftMouseDown, keyCode: 0, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 56, flags: [.option, .shift])
        monitor.flagsChanged(keyCode: 58, flags: [])
        XCTAssertEqual(taps, 0)
    }

    func testAHoldNeverCallsOnTap() async {
        var taps = 0
        monitor.onTap = { taps += 1 }
        await holdUntilListening()
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
        XCTAssertEqual(taps, 0)
    }

    func testAfterReleaseTheMicrophoneStaysClosedAndNothingReopensIt() async {
        await holdUntilListening()
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
        await eventually { voice.phase == .idle }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(engine.starts, 1)
        XCTAssertEqual(voice.phase, .idle)
    }

    func testAnotherKeyWithTheOptionKeyDownDiscardsAtOnce() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.pass()
        await eventually { engine.aheads == 1 }
        monitor.keyDown(keyCode: 0)
        await eventually { engine.discards == 1 }
        gate.open()
        await settle()
        XCTAssertEqual(engine.starts, 0)
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 58, flags: [])
        XCTAssertEqual(engine.discards, 1, "the release has nothing left to discard")
    }

    func testAMouseClickWithTheOptionKeyDownDiscardsAtOnce() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.pass()
        await eventually { engine.aheads == 1 }
        monitor.route(type: .leftMouseDown, keyCode: 0, flags: .option)
        await eventually { engine.discards == 1 }
        gate.open()
        await settle()
        XCTAssertEqual(engine.starts, 0)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAnotherModifierJoiningDiscardsAtOnce() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.pass()
        await eventually { engine.aheads == 1 }
        monitor.flagsChanged(keyCode: 55, flags: [.option, .command])
        await eventually { engine.discards == 1 }
        gate.open()
        await settle()
        XCTAssertEqual(engine.starts, 0)
        XCTAssertTrue(sent.isEmpty)
    }

    func testPressingWhileASessionRunsOpensNoMicrophone() async {
        voice.begin(source: .click)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        let before = engine.aheads
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        XCTAssertEqual(engine.aheads, before)
        voice.cancel()
    }

    func testTheKeyStartsAHoldSession() async {
        await holdUntilListening()
        XCTAssertEqual(voice.source, .hold)
        monitor.flagsChanged(keyCode: 58, flags: [])
    }

    func testReleaseBeforeThresholdIsANoOp() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        gate.open()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(sent.isEmpty)
    }

    func testAHoldAfterATapStillSendsTheTranscript() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        XCTAssertEqual(voice.phase, .idle)
        engine = FakeEngine(heard: "hello")

        await holdUntilListening()
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
    }

    func testHoldingPastThresholdListensAndReleaseSendsTheTranscript() async {
        await holdUntilListening()
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { sent == ["hello"] }
        XCTAssertEqual(voice.phase, .idle)
    }

    func testAnotherKeyBeforeTheThresholdAbandonsTheHold() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        XCTAssertFalse(monitor.keyDown(keyCode: 8))
        gate.open()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
    }

    func testAnotherKeyDuringListeningCancelsWithoutSending() async {
        await holdUntilListening()
        monitor.keyDown(keyCode: 8)
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 58, flags: [])
        await settle()
        XCTAssertTrue(sent.isEmpty)
        await eventually { engine.stops == 1 }
    }

    func testAddingAnotherModifierAbandonsTheHold() async {
        await holdUntilListening()
        monitor.flagsChanged(keyCode: 55, flags: [.option, .command])
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(sent.isEmpty)
    }

    func testEscapeCancelsAndIsConsumedOnlyWhileVoiceIsActive() async {
        XCTAssertFalse(monitor.keyDown(keyCode: PushToTalkMonitor.escapeKeyCode))
        await holdUntilListening()
        XCTAssertTrue(monitor.keyDown(keyCode: PushToTalkMonitor.escapeKeyCode))
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 58, flags: [])
        await settle()
        XCTAssertTrue(sent.isEmpty)
    }

    func testEscapeDuringANoticeDismissesItAtOnce() async {
        voice = VoiceController(makeEngine: { [unowned self] in engine },
                                send: { [unowned self] in sent.append($0); return true }, noticeDuration: .seconds(30))
        monitor = PushToTalkMonitor(voice: voice, pollInterval: .milliseconds(10),
                                    sleep: { [gate] in try await gate.wait($0) }, heldModifiers: { [keys] in keys.current }, keyDownCount: { [keys] in keys.keyDowns })
        voice.begin()
        engine.emit(.failed("The microphone changed. Try again."))
        await eventually { voice.phase == .notice }
        XCTAssertTrue(monitor.keyDown(keyCode: PushToTalkMonitor.escapeKeyCode))
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertNil(voice.notice)
        XCTAssertFalse(monitor.keyDown(keyCode: PushToTalkMonitor.escapeKeyCode), "once dismissed, Esc goes back to the notch")
    }

    func testRightOptionIgnoresTheLeftKey() async {
        monitor.apply(enabled: false, key: .rightOption)
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.open()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
        monitor.flagsChanged(keyCode: 58, flags: [])
        monitor.flagsChanged(keyCode: 61, flags: .option)
        await eventually { voice.phase == .preparing }
    }

    func testFnKeyStartsTheHold() async {
        monitor.apply(enabled: false, key: .fn)
        keys.current = [.function]
        monitor.flagsChanged(keyCode: 63, flags: .function)
        gate.open()
        await eventually { voice.phase == .preparing }
    }

    func testRepeatedPressWhileHoldingStartsOneSession() async {
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 61, flags: .option)
        gate.open()
        await eventually { voice.phase == .preparing }
        await settle()
        XCTAssertEqual(gate.delays.count, 2, "one grace and one remainder, from the first press only")
    }

    func testPressDuringAMicButtonSessionDoesNotTakeItOver() async {
        voice.begin()
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        monitor.flagsChanged(keyCode: 58, flags: .option)
        monitor.flagsChanged(keyCode: 58, flags: [])
        await settle()
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertTrue(gate.delays.isEmpty)
    }

    func testReleaseWithAnEngineThatNeverFinishesStillEndsTheSession() async {
        let hung = HangingEngine()
        voice = VoiceController(makeEngine: { hung }, send: { [unowned self] in sent.append($0); return true },
                                noticeDuration: .milliseconds(40), stopLimit: .milliseconds(80))
        monitor = PushToTalkMonitor(voice: voice, pollInterval: .milliseconds(10),
                                    sleep: { [gate] in try await gate.wait($0) }, heldModifiers: { [keys] in keys.current }, keyDownCount: { [keys] in keys.keyDowns })
        monitor.flagsChanged(keyCode: 58, flags: .option)
        gate.open()
        await eventually { voice.phase == .preparing }
        hung.emit(.listening)
        await eventually { voice.phase == .listening }
        XCTAssertEqual(voice.source, .hold)
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually("the session must not stay finishing") { voice.phase == .notice || voice.phase == .idle }
        await eventually { voice.phase == .idle }
        XCTAssertEqual(hung.stops, 1)
    }

    func testReleaseThatNeverArrivedIsDetectedFromTheLiveModifierState() async {
        await holdUntilListening()
        keys.current = []
        await eventually { sent == ["hello"] }
    }

    func testControlOnlyStartsAHoldWhenItIsTheAssignedKeyAlone() async {
        monitor.apply(enabled: true, key: .control)
        keys.current = [.control]
        monitor.flagsChanged(keyCode: 56, flags: [.control, .shift])
        monitor.flagsChanged(keyCode: 59, flags: [.control, .command])
        monitor.flagsChanged(keyCode: 58, flags: [.control])
        gate.open()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertEqual(engine.starts, 0)
        monitor.apply(enabled: false, key: .option)
    }

    func testNothingRestartsListeningAfterTheHoldEnds() async {
        await holdUntilListening()
        monitor.flagsChanged(keyCode: 58, flags: [])
        await eventually { voice.phase == .idle }
        let starts = engine.starts
        keys.current = []
        await settle()
        XCTAssertEqual(engine.starts, starts)
        XCTAssertEqual(voice.phase, .idle)
    }

    private func makeCore() throws -> (RickCore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-ptt-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        return (RickCore(database: try RickDatabase.inMemory(), home: home), root)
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

    func testRickOwnEventsAreRecognisedAndAUserKeyIsNot() throws {
        let own = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: true))
        own.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        XCTAssertTrue(RickInputTag.isOwn(own))
        XCTAssertFalse(RickInputTag.isOwn(nil))
    }

    func testKeyCodeIsReadOnlyFromKeyEvents() throws {
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertEqual(PushToTalkMonitor.keyCode(of: click), 0)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0x35))
        XCTAssertEqual(PushToTalkMonitor.keyCode(of: key), 0x35)
    }
}
