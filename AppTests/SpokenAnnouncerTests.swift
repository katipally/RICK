@testable import Rick
import Foundation
import RChat
import XCTest

@MainActor
final class SpokenAnnouncerTests: XCTestCase {
    private let speech = RecordingSpeech()
    private var replies: SpokenReplies!
    private var announcer: SpokenAnnouncer!
    private var enabled = true, taskResults = true, chatIdle = true, voiceIdle = true, approvalsIdle = true
    private var offset = Duration.zero
    private let start = ContinuousClock.now

    override func setUp() async throws {
        replies = SpokenReplies(speech: speech, enabled: { true })
        announcer = SpokenAnnouncer(replies: replies, enabled: { [unowned self] in enabled }, taskResults: { [unowned self] in taskResults }, chatIdle: { [unowned self] in chatIdle },
                                    voiceIdle: { [unowned self] in voiceIdle }, approvalsIdle: { [unowned self] in approvalsIdle },
                                    now: { [unowned self] in start + offset }, recheck: .milliseconds(10))
    }

    private func notice(_ kind: BackgroundNotice.Kind, task: String = "t1", title: String = "Weekly report") -> BackgroundNotice {
        BackgroundNotice(id: UUID().uuidString, taskID: task, title: title, kind: kind)
    }

    private func quiet() async { try? await Task.sleep(for: .milliseconds(80)) }

    func testSpeaksAFinishedTaskWhenEverythingIsQuiet() async {
        announcer.enqueue(notice(.finished(ok: true, summary: "Sent to alex.")))
        await eventually { !speech.said.isEmpty }
        XCTAssertEqual(speech.said, ["Your task Weekly report finished. Sent to alex."])
    }

    func testSaysAPlainLineWhenQuietAndNothingWhenDisabled() async {
        announcer.say("Timer done: Tea")
        await eventually { speech.said == ["Timer done: Tea"] }
        enabled = false
        announcer.say("Timer done: Eggs")
        await quiet()
        XCTAssertEqual(speech.said, ["Timer done: Tea"])
    }

    func testSpeakTaskResultsOffSilencesTasksButNotPlainLines() async {
        taskResults = false
        announcer.enqueue(notice(.finished(ok: true, summary: "Done.")))
        announcer.say("Timer done: Tea")
        await eventually { speech.said == ["Timer done: Tea"] }
    }

    func testClearDropsWhatIsWaitingSoNothingIsSpokenLater() async {
        chatIdle = false
        announcer.enqueue(notice(.finished(ok: true, summary: "Done.")))
        announcer.clear()
        chatIdle = true
        await quiet()
        XCTAssertTrue(speech.said.isEmpty)
    }

    func testOnlyAQuestionMarksTheLineAsWaitingForAnAnswer() async {
        announcer.enqueue(notice(.finished(ok: true, summary: "Done.")))
        await eventually { !speech.said.isEmpty }
        XCTAssertFalse(replies.asked)
        announcer.enqueue(notice(.question("Which folder?", options: [])))
        await eventually { replies.asked }
    }

    func testEachGateHoldsTheNoticeUntilItOpens() async {
        let gates: [(String, ReferenceWritableKeyPath<SpokenAnnouncerTests, Bool>)] = [("chat", \.chatIdle), ("voice", \.voiceIdle), ("approvals", \.approvalsIdle)]
        for (name, gate) in gates {
            self[keyPath: gate] = false
            announcer.enqueue(notice(.finished(ok: true, summary: "Done.")))
            await quiet()
            XCTAssertTrue(speech.said.isEmpty, "\(name) busy")
            self[keyPath: gate] = true
            await eventually("\(name) idle") { !speech.said.isEmpty }
            speech.said = []
        }
    }

    func testWaitsWhileRickIsSpeakingAndSaysNothingWhenTurnedOff() async {
        speech.holdOpen = true
        replies.announce("Earlier line.")
        await eventually { replies.isSpeaking }
        announcer.enqueue(notice(.question("Which folder?", options: [])))
        await quiet()
        XCTAssertEqual(speech.said, ["Earlier line."])
        speech.holdOpen = false
        speech.finish()
        await eventually { speech.said.count == 2 }
        XCTAssertEqual(speech.said.last, "Task Weekly report asks: Which folder?")

        enabled = false
        announcer.enqueue(notice(.finished(ok: true, summary: "Quiet.")))
        await quiet()
        XCTAssertEqual(speech.said.count, 2)
    }

    func testAFailureIsNotCalledFinishedAndProgressIsRateLimitedPerTask() async {
        announcer.enqueue(notice(.finished(ok: false, summary: "No network.")))
        await eventually { speech.said.count == 1 }
        XCTAssertEqual(speech.said[0], "Your task Weekly report did not finish. No network.")

        announcer.enqueue(notice(.progress("Half done."), task: "p"))
        await eventually { speech.said.count == 2 }
        announcer.enqueue(notice(.progress("Most done."), task: "p"))
        announcer.enqueue(notice(.progress("Other task."), task: "q", title: "Backup"))
        await eventually { speech.said.count == 3 }
        XCTAssertEqual(speech.said.last, "Task Backup: Other task.")
        offset = .seconds(61)
        announcer.enqueue(notice(.progress("Nearly."), task: "p"))
        await eventually { speech.said.count == 4 }
        XCTAssertEqual(speech.said.last, "Task Weekly report: Nearly.")
    }
}
