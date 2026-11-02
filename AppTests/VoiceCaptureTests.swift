@testable import Rick
import Foundation
import RChat
import XCTest

@MainActor
final class VoiceCaptureTests: XCTestCase {
    private var sent: [String] = []
    private var heard: [String] = []
    private var abandoned = 0

    private func makeVoice(heard said: String, busy: Bool, answer: String? = nil, capturing: Bool = true) -> (VoiceController, FakeEngine) {
        let engine = FakeEngine(heard: said)
        let voice = VoiceController(makeEngine: { engine }, isBusy: { busy }, send: { [unowned self] in sent.append($0); return true }, capture: { [unowned self] in
            capturing ? VoiceController.Capture(heard: { [unowned self] in heard.append($0); return answer }, abandoned: { [unowned self] in abandoned += 1 }) : nil
        }, noticeDuration: .milliseconds(40))
        return (voice, engine)
    }

    private func hold(_ voice: VoiceController, _ engine: FakeEngine) async {
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.finish()
    }

    func testAHoldThatAnswersAnApprovalWorksWhileRickIsBusyAndNeverBecomesAMessage() async {
        let (voice, engine) = makeVoice(heard: "confirm", busy: true)
        await hold(voice, engine)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(heard, ["confirm"])
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(abandoned, 0)
    }

    func testAnAnswerThatDidNotSettleTheApprovalShowsItsLine() async {
        let (voice, engine) = makeVoice(heard: "confirm", busy: true, answer: "That was already answered.")
        await hold(voice, engine)
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "That was already answered.")
        XCTAssertTrue(sent.isEmpty)
    }

    func testWithNoApprovalWaitingARunningChatStillRefusesTheHold() async {
        let (voice, _) = makeVoice(heard: "confirm", busy: true, capturing: false)
        voice.begin(source: .hold)
        XCTAssertEqual(voice.phase, .notice)
        XCTAssertEqual(voice.notice, "Rick is busy. Try again in a moment.")
        XCTAssertTrue(heard.isEmpty && sent.isEmpty)
    }

    func testWithNoApprovalWaitingADictationIsSentAsBefore() async {
        let (voice, engine) = makeVoice(heard: "open the pod bay doors", busy: false, capturing: false)
        await hold(voice, engine)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(sent, ["open the pod bay doors"])
        XCTAssertTrue(heard.isEmpty)
    }

    func testEscOrAFailureGivesTheApprovalBackToTheOtherSurfaces() async {
        let (voice, engine) = makeVoice(heard: "", busy: true)
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.cancel()
        XCTAssertEqual(abandoned, 1)

        let (failing, failingEngine) = makeVoice(heard: "", busy: true)
        failing.begin(source: .hold)
        failingEngine.emit(.failed("Microphone access is off for Rick."))
        await eventually { failing.phase == .notice }
        XCTAssertEqual(abandoned, 2)
        XCTAssertTrue(heard.isEmpty && sent.isEmpty)
    }

    func testSilenceKeepsTheApprovalWindowOpen() async {
        let (voice, engine) = makeVoice(heard: "", busy: true)
        await hold(voice, engine)
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Didn't catch that.")
        XCTAssertEqual(abandoned, 0)
        XCTAssertTrue(heard.isEmpty && sent.isEmpty)
    }
}
