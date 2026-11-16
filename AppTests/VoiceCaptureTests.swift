@testable import Rick
@preconcurrency import AVFoundation
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class VoiceCaptureTests: XCTestCase {
    private var sent: [String] = []
    private var heard: [String] = []
    private var abandoned = 0

    private func makeVoice(heard said: String, answer: String? = nil, capturing: Bool = true) -> (VoiceController, FakeEngine) {
        let engine = FakeEngine(heard: said)
        let voice = VoiceController(makeEngine: { engine }, send: { [unowned self] in sent.append($0); return true }, capture: { [unowned self] in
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
        let (voice, engine) = makeVoice(heard: "confirm")
        await hold(voice, engine)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(heard, ["confirm"])
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(abandoned, 0)
    }

    func testAnAnswerThatDidNotSettleTheApprovalShowsItsLine() async {
        let (voice, engine) = makeVoice(heard: "confirm", answer: "That was already answered.")
        await hold(voice, engine)
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "That was already answered.")
        XCTAssertTrue(sent.isEmpty)
    }

    func testWithNoApprovalWaitingAHoldWhileRickIsBusySendsTheWordsAsASteer() async {
        let (voice, engine) = makeVoice(heard: "also check beta", capturing: false)
        await hold(voice, engine)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(sent, ["also check beta"])
        XCTAssertTrue(heard.isEmpty)
    }

    func testWithNoApprovalWaitingADictationIsSentAsBefore() async {
        let (voice, engine) = makeVoice(heard: "open the pod bay doors", capturing: false)
        await hold(voice, engine)
        await eventually { voice.phase == .idle }
        XCTAssertEqual(sent, ["open the pod bay doors"])
        XCTAssertTrue(heard.isEmpty)
    }

    func testEscOrAFailureGivesTheApprovalBackToTheOtherSurfaces() async {
        let (voice, engine) = makeVoice(heard: "")
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        voice.cancel()
        XCTAssertEqual(abandoned, 1)

        let (failing, failingEngine) = makeVoice(heard: "")
        failing.begin(source: .hold)
        failingEngine.emit(.failed("Microphone access is off for Rick."))
        await eventually { failing.phase == .notice }
        XCTAssertEqual(abandoned, 2)
        XCTAssertTrue(heard.isEmpty && sent.isEmpty)
    }

    func testSilenceKeepsTheApprovalWindowOpen() async {
        let (voice, engine) = makeVoice(heard: "")
        await hold(voice, engine)
        await eventually { voice.phase == .notice }
        XCTAssertEqual(voice.notice, "Didn't catch that.")
        XCTAssertEqual(abandoned, 0)
        XCTAssertTrue(heard.isEmpty && sent.isEmpty)
    }

    func testAStopThatTimedOutNeverAnswersWithAHalfHeardTranscript() async {
        let engine = HangingEngine()
        let voice = VoiceController(makeEngine: { engine }, send: { [unowned self] in sent.append($0); return true }, capture: { [unowned self] in
            VoiceController.Capture(heard: { [unowned self] in heard.append($0); return nil }, abandoned: { [unowned self] in abandoned += 1 })
        }, noticeDuration: .milliseconds(40), stopLimit: .milliseconds(60))
        voice.begin(source: .hold)
        engine.emit(.listening)
        await eventually { voice.phase == .listening }
        engine.emit(.partial("yes"))
        await eventually { voice.transcript == "yes" }
        voice.finish()
        await eventually { voice.phase == .idle }
        XCTAssertEqual(heard, [""], "an answer needs a final transcript, so \"yes\" cut off mid-word is unclear")
        XCTAssertTrue(sent.isEmpty)
    }
}

final class PreRollTests: XCTestCase {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 1_000, channels: 1)!
    private let time = AVAudioTime(hostTime: 0)

    /// A buffer of `frames` samples, all equal to `value`, so its place in the stream can be told from what comes out.
    private func buffer(_ value: Float, frames: Int = 100) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        buffer.floatChannelData![0].update(repeating: value, count: frames)
        return buffer
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Float] = []
        var heard: [Float] { lock.withLock { values } }
        func take(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) { lock.withLock { values.append(buffer.floatChannelData![0][0]) } }
    }

    func testWhatWasHeardBeforeTheAnalyzerIsReadyIsHandedOverInOrderThenLiveBuffersFollow() {
        let preRoll = PreRoll()
        let first = buffer(1)
        preRoll.receive(first, time)
        first.floatChannelData![0].update(repeating: 9, count: 100)
        preRoll.receive(buffer(2), time)
        let sink = Sink()
        preRoll.attach(sink.take)
        XCTAssertEqual(sink.heard, [1, 2], "the first words are kept, and the audio thread's reused buffer was copied")
        preRoll.receive(buffer(3), time)
        XCTAssertEqual(sink.heard, [1, 2, 3])
    }

    func testOnlyTheLastSecondsAreHeldWhenTheWaitIsLong() {
        let preRoll = PreRoll(limit: 0.35)
        for value in 1...6 { preRoll.receive(buffer(Float(value)), time) }
        let sink = Sink()
        preRoll.attach(sink.take)
        XCTAssertEqual(sink.heard, [4, 5, 6], "each buffer is a tenth of a second")
    }

    func testClearingDropsEverythingUnheard() {
        let preRoll = PreRoll()
        preRoll.receive(buffer(1), time)
        preRoll.clear()
        let sink = Sink()
        preRoll.attach(sink.take)
        XCTAssertTrue(sink.heard.isEmpty, "a discarded press hands nothing to anyone")
        preRoll.clear()
        preRoll.receive(buffer(2), time)
        XCTAssertEqual(sink.heard, [], "nothing is passed on after a clear")
    }

    func testEmptyBuffersAreNotKept() {
        let preRoll = PreRoll()
        preRoll.receive(buffer(1, frames: 0), time)
        let sink = Sink()
        preRoll.attach(sink.take)
        XCTAssertTrue(sink.heard.isEmpty)
    }
}

private struct StubDelegate: TaskDelegating {
    let steered: Steered
    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary { BackgroundSummary(id: "x", title: "", status: .running) }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws { await MainActor.run { steered.texts.append(id + ":" + text) } }
    func stop(_ id: TaskID) async throws {}
}

private final class Steered: @unchecked Sendable { var texts: [String] = [] }

@MainActor
final class VoiceRoutingTests: XCTestCase {
    func testAnApprovalBeatsATaskQuestionAndBothBeatTheChat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-route-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try RickDatabase.inMemory()
        let core = RickCore(database: database, home: home)
        try core.settingsFile.update { $0.approvalMode = .askOnce }
        let approvals = VoiceApprovals(approver: core.approver, speech: RecordingSpeech(), canHear: { true }, keyLabel: { "Option" })
        approvals.start()
        let store = TaskStore(database: database)
        let steered = Steered()
        let tasks = BackgroundTasks(store: store)
        tasks.delegate = StubDelegate(steered: steered)

        XCTAssertNil(VoiceController.Capture.answering(approvals: approvals, tasks: tasks), "nothing waits, so the words go to the chat")

        _ = try await store.create(TaskRecord(id: "bg1", origin: TaskRecord.backgroundOrigin, goal: "Sort the invoices."), events: [])
        await tasks.apply(EventEnvelope(seq: 1, taskID: "bg1", turnID: nil, event: .taskCreated(goal: "Sort the invoices.", origin: TaskRecord.backgroundOrigin)))
        _ = try await store.update("bg1") { $0.status = .needsInput; $0.progress = "Asked: Which folder?"; return [] }
        await tasks.apply(EventEnvelope(seq: 2, taskID: "bg1", turnID: nil, event: .question(id: "q_1", text: "Which folder?", options: [])))
        XCTAssertNotNil(tasks.activeQuestion)

        let question = try XCTUnwrap(VoiceController.Capture.answering(approvals: approvals, tasks: tasks))
        XCTAssertEqual(question.heard(""), "Didn't catch that.")
        XCTAssertNil(question.heard("Docs"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(steered.texts, ["bg1:Docs"])

        let asked = Task { try await core.approver.authorize(ApprovalRequest(tool: "mail", action: "send", summary: "Send hi to a@b.com", risk: .externalEffect)) }
        await eventually { approvals.waitingID != nil }
        let approval = try XCTUnwrap(VoiceController.Capture.answering(approvals: approvals, tasks: tasks))
        XCTAssertNil(approval.heard("confirm"))
        _ = try await asked.value
        XCTAssertEqual(steered.texts, ["bg1:Docs"], "the approval took the words, the question did not")
    }
}
