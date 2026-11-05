@testable import Rick
import Foundation
import RChat
import RCore
import XCTest

@MainActor
final class RecordingSpeech: SpeechOutput {
    var said: [String] = []
    var stops = 0
    var holdOpen = false
    let level: Float = 0
    private var open: CheckedContinuation<Bool, Never>?
    private var queued = 0

    var isSpeaking: Bool { queued > 0 }

    func speak(_ text: String) async -> Bool {
        said.append(text)
        guard holdOpen else { return true }
        return await withCheckedContinuation { open = $0 }
    }
    func enqueue(_ text: String) { said.append(text); queued += 1 }
    func drained() async -> Bool {
        guard queued > 0 else { return true }
        guard holdOpen else { queued = 0; return true }
        return await withCheckedContinuation { open = $0 }
    }
    func stop() { stops += 1; queued = 0; open?.resume(returning: false); open = nil }
    func finish() { queued = 0; open?.resume(returning: true); open = nil }
}

@MainActor
final class HandsFreeControllerTests: XCTestCase {
    private var engines: [FakeEngine] = []
    private var sent: [String] = []
    private var settings = HandsFreeSettings(enabled: true, endpoint: .milliseconds(60), conversationMode: false, conversationWindow: .milliseconds(80))
    private var approvalsIdle = true
    private var chatIdle = true
    private var hearing = true
    private let speech = RecordingSpeech()
    private var replies: SpokenReplies!
    private var voice: VoiceController!
    private var handsFree: HandsFreeController!

    override func setUp() async throws {
        replies = SpokenReplies(speech: speech, enabled: { true })
        voice = VoiceController(makeEngine: { [unowned self] in
            let engine = FakeEngine(heard: "open mail")
            engines.append(engine)
            return engine
        }, send: { [unowned self] in sent.append($0); return true }, noticeDuration: .milliseconds(20))
        handsFree = HandsFreeController(voice: voice, replies: replies, settings: { [unowned self] in settings }, approvalsIdle: { [unowned self] in approvalsIdle },
                                        chatIdle: { [unowned self] in chatIdle }, canHear: { [unowned self] in hearing })
        replies.onIdle = { [unowned self] in handsFree.finishedSpeaking() }
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(450)) }

    func testATapDoesNothingUnlessHandsFreeIsOnAndSetToTap() async {
        settings.enabled = false
        handsFree.tapped()
        settings = HandsFreeSettings(enabled: true, trigger: "chord")
        handsFree.tapped()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertTrue(engines.isEmpty)
    }

    func testATapOpensTheMicrophoneAsAClickSessionThatSendsWhenTheTranscriptGoesQuiet() async {
        handsFree.tapped()
        await eventually { voice.phase == .preparing }
        XCTAssertEqual(voice.source, .click)
        engines[0].emit(.listening)
        await eventually { voice.phase == .listening }
        engines[0].emit(.partial("open mail"))
        await eventually { sent == ["open mail"] }
    }

    func testATapWhileListeningSendsEarly() async {
        handsFree.tapped()
        await eventually { voice.phase == .preparing }
        engines[0].emit(.listening)
        await eventually { voice.phase == .listening }
        engines[0].emit(.partial("open mail"))
        handsFree.tapped()
        await eventually { sent == ["open mail"] }
    }

    func testATapWhileRickSpeaksCutsItAndListens() async {
        speech.holdOpen = true
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: .textSnapshot(text: "One. Two. "))
        await eventually { !speech.said.isEmpty }
        XCTAssertTrue(replies.isSpeaking)
        handsFree.tapped()
        XCTAssertEqual(speech.stops, 1)
        await eventually { voice.phase == .preparing }
    }

    func testTheMicrophoneStaysClosedWhileAnApprovalIsPending() async {
        approvalsIdle = false
        handsFree.tapped()
        await settle()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertFalse(handsFree.canOpenMic)
        approvalsIdle = true
        XCTAssertTrue(handsFree.canOpenMic)
    }

    func testTheMicrophoneIsGatedWhileRickSpeaks() async {
        speech.holdOpen = true
        replies.announce("Your task finished.")
        await eventually { !speech.said.isEmpty }
        XCTAssertFalse(handsFree.canOpenMic)
        speech.finish()
        await eventually { !replies.isSpeaking }
        XCTAssertTrue(handsFree.canOpenMic)
    }

    func testConversationModeListensOnceAfterASpokenReplyAndClosesQuietlyWithoutLooping() async {
        settings.conversationMode = true
        replies.sentByVoice(during: 1)
        replies.settled(run: 1, reply: "All done.")
        await eventually(timeout: .seconds(3)) { voice.phase == .preparing }
        XCTAssertEqual(voice.source, .click)
        engines[0].emit(.listening)
        await eventually { voice.phase == .idle }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(voice.notice, "nothing heard closes without a notice")
        await settle()
        XCTAssertEqual(engines.count, 1, "no second window without a new spoken reply")
        handsFree.chatBecameIdle()
        await settle()
        XCTAssertEqual(engines.count, 1)
    }

    func testConversationModeDoesNotReopenAfterAnAnnouncementOrWithAnApprovalPending() async {
        settings.conversationMode = true
        replies.announce("A task finished.")
        await settle()
        XCTAssertTrue(engines.isEmpty, "an announcement is not a reply")

        approvalsIdle = false
        replies.sentByVoice(during: 2)
        replies.settled(run: 2, reply: "Reply.")
        await settle()
        approvalsIdle = true
        handsFree.chatBecameIdle()
        await settle()
        XCTAssertTrue(engines.isEmpty)
    }

    func testConversationModeWaitsForTheChatToGoIdle() async {
        settings.conversationMode = true
        chatIdle = false
        replies.sentByVoice(during: 1)
        replies.settled(run: 1, reply: "Partway.")
        await settle()
        XCTAssertTrue(engines.isEmpty)
        chatIdle = true
        handsFree.chatBecameIdle()
        await eventually(timeout: .seconds(3)) { voice.phase == .preparing }
    }

    func testSendingAMessageDisarmsTheFollowUp() async {
        settings.conversationMode = true
        chatIdle = false
        replies.sentByVoice(during: 1)
        replies.settled(run: 1, reply: "Partway.")
        await settle()
        handsFree.userSent()
        chatIdle = true
        handsFree.chatBecameIdle()
        await settle()
        XCTAssertTrue(engines.isEmpty)
    }

    func testATapThatCutsSpeechStillWaitsOutTheTailBeforeOpening() async {
        speech.holdOpen = true
        replies.announce("A long announcement.")
        await eventually { replies.isSpeaking }
        handsFree.tapped()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.phase, .idle, "the end of the cut speech is not heard as the person")
        await eventually { voice.phase == .preparing }
    }

    func testTheMicrophoneStaysClosedWhenVoiceOrTapToTalkStopsBeingUsableDuringTheTail() async {
        for change in [{ self.hearing = false }, { self.settings.enabled = false }] {
            speech.holdOpen = true
            replies.announce("A long announcement.")
            await eventually { replies.isSpeaking }
            handsFree.tapped()
            change()
            await settle()
            XCTAssertTrue(engines.isEmpty)
            XCTAssertEqual(voice.phase, .idle)
            (hearing, settings.enabled, speech.holdOpen) = (true, true, false)
        }
    }

    func testConversationModeOpensOnceAndAnAnnouncementAfterItNeverOpensItAgain() async {
        settings.conversationMode = true
        replies.sentByVoice(during: 1)
        replies.settled(run: 1, reply: "All done.")
        await eventually(timeout: .seconds(3)) { voice.phase == .preparing }
        engines[0].emit(.listening)
        await eventually { voice.phase == .idle }
        replies.announce("A task finished.")
        await settle()
        XCTAssertEqual(engines.count, 1)
    }

    func testASpokenTaskQuestionOpensTheMicrophoneOnceForTheAnswerWhenTapToTalkIsOn() async {
        replies.announce("Task Sort asks: which folder?", asking: true)
        await eventually(timeout: .seconds(3)) { voice.phase == .preparing }
        engines[0].emit(.listening)
        await eventually { voice.phase == .idle }
        replies.announce("Another line.")
        await settle()
        XCTAssertEqual(engines.count, 1)

        settings.enabled = false
        replies.announce("Task Sort asks: which file?", asking: true)
        await settle()
        XCTAssertEqual(engines.count, 1, "no tap to talk, no conversation mode")
    }
    func testSpeakingOverRickCutsItAndListensAtOnceButOnlyWithTheSwitchAndConversationMode() async {
        speech.holdOpen = true
        replies.announce("A long announcement.")
        await eventually { replies.isSpeaking }
        handsFree.bargedIn()
        settings.bargeIn = true
        handsFree.bargedIn()
        await settle()
        XCTAssertEqual(speech.stops, 0, "the switch is on but conversation mode is not")
        XCTAssertTrue(engines.isEmpty)

        settings.conversationMode = true
        handsFree.bargedIn()
        XCTAssertEqual(speech.stops, 1)
        await eventually(timeout: .milliseconds(200)) { voice.phase == .preparing }
        XCTAssertEqual(voice.source, .click)
    }

    func testSpeakingOverRickDoesNothingWhenNothingIsSpoken() async {
        settings.bargeIn = true
        settings.conversationMode = true
        handsFree.bargedIn()
        await settle()
        XCTAssertTrue(engines.isEmpty)
    }

    func testHeyRickListensWithTheWordsAfterItLeadingTheRequestOnlyWhenTheWakeWordIsOn() async {
        handsFree.woke(saying: "open mail")
        await settle()
        XCTAssertTrue(engines.isEmpty)

        settings.wakeWord = true
        handsFree.woke(saying: "open mail")
        await eventually { voice.phase == .preparing }
        XCTAssertEqual(voice.transcript, "open mail")
        engines[0].heard = "and reply"
        engines[0].emit(.listening)
        await eventually { voice.phase == .listening }
        engines[0].emit(.partial("and reply"))
        await eventually { sent == ["open mail and reply"] }
    }

    func testHeyRickWithNothingMoreSaidSendsTheWordsItWasGivenOnceTheTranscriptGoesQuiet() async {
        settings.wakeWord = true
        handsFree.woke(saying: "open mail")
        await eventually { voice.phase == .preparing }
        engines[0].heard = ""
        engines[0].emit(.listening)
        await eventually { sent == ["open mail"] }
    }

    func testHeyRickCutsWhateverRickIsSayingFirst() async {
        settings.wakeWord = true
        speech.holdOpen = true
        replies.announce("A long announcement.")
        await eventually { replies.isSpeaking }
        handsFree.woke(saying: "")
        XCTAssertEqual(speech.stops, 1)
        await eventually { voice.phase == .preparing }
    }
}
