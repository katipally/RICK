@testable import Rick
import AppKit
import Observation
import RHome
import XCTest

@MainActor @Observable
private final class ConditionsBox {
    var conditions = WakeConditions()
}

@MainActor
final class WakeWordTests: XCTestCase {
    func testThePhraseOnItsOwnMatchesHoweverTheTranscriberWritesIt() {
        for heard in ["Hey Rick", "hey rick", "Hey, Rick!", "HEY RICK.", "Hey Rïck", "Hey-Rick", "hay rick", "Hey Ric", "hey rik?"] {
            XCTAssertEqual(WakePhrase.hear(heard), .phrase, heard)
        }
    }

    func testThePhraseInsideRunningSpeechOrANearMissIsOtherWords() {
        for heard in ["so hey rick open mail", "Hey, Rick said he'd come", "I told him hey Rick", "Rick", "Hey Nick", "Hey Rich", "Hey Rickshaw", "Hey brick", "They rick", "Rick hey", "Hey there Rick", "heyrick"] {
            XCTAssertEqual(WakePhrase.hear(heard), .other, heard)
        }
        for heard in ["", "  ", "Hey", "hay,"] { XCTAssertEqual(WakePhrase.hear(heard), .nothing, heard) }
    }

    func testThePhraseAloneAfterQuietWakesOnceThePauseAfterItHasPassed() {
        var spotter = WakeSpotter()
        let start = ContinuousClock.now
        XCTAssertTrue(spotter.hear(.phrase, segment: 3, at: start))
        XCTAssertFalse(spotter.due(at: start + .milliseconds(300)), "the pause after it has not passed yet")
        XCTAssertFalse(spotter.hear(.phrase, segment: 3, at: start + .milliseconds(400)), "the same result reported again starts no second wait")
        XCTAssertTrue(spotter.due(at: start + WakeSpotter.pause))
        XCTAssertFalse(spotter.hear(.phrase, segment: 3, at: start + .seconds(2)), "the final result for the phrase that already woke")
        XCTAssertTrue(spotter.hear(.phrase, segment: 9, at: start + .seconds(5)), "said again later")
    }

    func testWordsRightAfterThePhraseCancelTheWake() {
        var spotter = WakeSpotter()
        let start = ContinuousClock.now
        XCTAssertTrue(spotter.hear(.phrase, segment: 0, at: start))
        XCTAssertFalse(spotter.hear(.other, segment: 0, at: start + .milliseconds(300)), "hey, Rick said...")
        XCTAssertFalse(spotter.due(at: start + .seconds(1)))
    }

    func testThePhraseRightAfterOtherWordsNeverWakes() {
        var spotter = WakeSpotter()
        let start = ContinuousClock.now
        _ = spotter.hear(.other, segment: 0, at: start)
        XCTAssertFalse(spotter.hear(.phrase, segment: 2, at: start + .milliseconds(300)), "I told him, hey Rick")
        XCTAssertFalse(spotter.due(at: start + .seconds(2)))
        XCTAssertTrue(spotter.hear(.phrase, segment: 6, at: start + WakeSpotter.pause + .milliseconds(300)), "after a pause it counts")
    }

    func testTheGatePassesSoundWithTheAudioJustBeforeItAndAShortTailAfter() {
        var gate = LoudnessGate<Int>(threshold: -50, lead: 0.25, hangover: 0.25)
        XCTAssertEqual(gate.pass(1, seconds: 0.125, decibels: -70), [])
        XCTAssertEqual(gate.pass(2, seconds: 0.125, decibels: -70), [])
        XCTAssertEqual(gate.pass(3, seconds: 0.125, decibels: -70), [], "only `lead` is kept, so the oldest goes")
        XCTAssertEqual(gate.pass(4, seconds: 0.125, decibels: -30), [2, 3, 4], "speech starts")
        XCTAssertEqual(gate.pass(5, seconds: 0.125, decibels: -70), [5], "the tail after it")
        XCTAssertEqual(gate.pass(6, seconds: 0.125, decibels: -70), [6])
        XCTAssertEqual(gate.pass(7, seconds: 0.125, decibels: -70), [], "quiet again: nothing reaches the transcriber")
        XCTAssertEqual(gate.pass(8, seconds: 0.125, decibels: -.infinity), [])
        XCTAssertEqual(gate.pass(9, seconds: 0.125, decibels: -50), [7, 8, 9], "the threshold itself counts as sound")
    }

    func testTheGateDefaultsAreTheNamedConstants() {
        let gate = LoudnessGate<Int>()
        XCTAssertEqual(gate.threshold, WakeListener.quietLevel)
        XCTAssertEqual(gate.lead, WakeListener.lead)
        XCTAssertGreaterThan(Duration.seconds(WakeListener.hangover), WakeSpotter.pause, "the transcriber must hear the pause after the phrase to finish it")
    }

    func testAWakeOpensTheNotchAsTheUsersWithTheKeyboard() throws {
        let vm = NotchViewModel(screen: try XCTUnwrap(NSScreen.screens.first))
        vm.open(on: .chats)
        XCTAssertEqual(vm.state, .open)
        XCTAssertFalse(vm.isAutoOpened, "only a panel that is not auto-opened takes the keyboard")
        XCTAssertFalse(vm.isPeeking)
    }

    func testOnePhraseWakesOnceHoweverOftenItIsReported() {
        var trigger = WakeTrigger()
        let start = ContinuousClock.now
        XCTAssertTrue(trigger.fire(at: start, blocked: false))
        XCTAssertFalse(trigger.fire(at: start + .milliseconds(300), blocked: false), "a partial result repeating the phrase")
        XCTAssertFalse(trigger.fire(at: start + .milliseconds(1_900), blocked: false), "each repeat extends the window")
        XCTAssertTrue(trigger.fire(at: start + .milliseconds(1_900) + WakeTrigger.rearm, blocked: false), "said again after a pause")
    }

    func testAMatchWhileBlockedNeverWakesAndHoldsBackTheRestOfThatPhrase() {
        var trigger = WakeTrigger()
        let start = ContinuousClock.now
        XCTAssertFalse(trigger.fire(at: start, blocked: true), "the notch is open or Rick is working in another app")
        XCTAssertFalse(trigger.fire(at: start + .milliseconds(500), blocked: false), "the block lifted mid-phrase")
        XCTAssertTrue(trigger.fire(at: start + .milliseconds(500) + WakeTrigger.rearm, blocked: false))
    }

    func testEachConditionPausesAndOpenOrBusyOnlyIgnoresMatches() {
        XCTAssertNil(WakeConditions(enabled: true).pause)
        XCTAssertNil(WakeConditions(enabled: true, notchOpen: true, computerUse: true, turnRunning: true).pause, "a match is ignored, but listening goes on")
        XCTAssertEqual(WakeConditions(away: true).pause, .away)
        XCTAssertEqual(WakeConditions(lowPower: true).pause, .lowPower)
        XCTAssertEqual(WakeConditions(meeting: true).pause, .meeting)
        XCTAssertEqual(WakeConditions(talking: true).pause, .talking)
        XCTAssertEqual(WakeConditions(speaking: true).pause, .speaking)
        XCTAssertEqual(WakeConditions(dormant: true).pause, .dormant)
        XCTAssertEqual(WakeConditions(bluetoothInput: true).pause, .bluetoothInput)
        XCTAssertEqual(WakeConditions(away: true, talking: true).pause, .away, "the reason that lasts longest is the one shown")
    }

    func testTheWakeWordIsOffUntilOnAndShowsEachPauseWithoutOpeningRick() async {
        let box = ConditionsBox()
        let wake = WakeWord(audio: VoiceAudioEngine(graph: FakeAudioGraph()), conditions: { box.conditions }, open: { XCTFail("a pause never opens Rick") })
        wake.start()
        await eventually { wake.state == .off }
        box.conditions = WakeConditions(enabled: true, talking: true)
        await eventually { wake.state == .paused(.talking) }
        box.conditions.talking = false
        box.conditions.meeting = true
        await eventually { wake.state == .paused(.meeting) }
        box.conditions.meeting = false
        box.conditions.speaking = true
        await eventually { wake.state == .paused(.speaking) }
        box.conditions.enabled = false
        await eventually { wake.state == .off }
    }

    func testThePhraseIsOneConstantAndTheSettingIsOnByDefault() {
        XCTAssertEqual(WakePhrase.text, "Hey Rick")
        XCTAssertTrue(RickSettings().wakeWord, "on by default")
    }
}
