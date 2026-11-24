import Foundation
import RHome
import RStore
import Testing
@testable import RChat

@MainActor private final class FakeSpeech: SpeechOutput {
    var said: [String] = []
    var stops = 0
    var holdOpen = false
    var canSpeak = true
    var prewarms = 0
    /// Set to report words the way an output that can tell does: `heard` is moved by the test.
    var tracksWords = false
    var heard = 0.0
    private var queuedWords = 0
    /// The turn each queued line was labeled with.
    var turns: [String?] = []
    let level: Float = 0
    private var open: CheckedContinuation<Bool, Never>?
    private var queued = 0
    private var waiting: CheckedContinuation<Bool, Never>?

    var isSpeaking: Bool { queued > 0 }
    var wordsSpoken: (queued: Int, heard: Double)? { tracksWords ? (queuedWords, heard) : nil }

    func speak(_ text: String) async -> Bool {
        said.append(text)
        open?.resume(returning: false); open = nil
        guard canSpeak else { return false }
        guard holdOpen else { return true }
        return await withCheckedContinuation { open = $0 }
    }
    func enqueue(_ text: String) { said.append(text); queued += 1; queuedWords += text.split(separator: " ").count; turns.append(TurnTag.current?.turn) }
    func prewarm() { prewarms += 1 }
    func drained() async -> Bool {
        guard queued > 0 else { return true }
        guard holdOpen else { queued = 0; return canSpeak }
        return await withCheckedContinuation { waiting = $0 }
    }
    func stop() {
        stops += 1; queued = 0
        open?.resume(returning: false); open = nil
        waiting?.resume(returning: false); waiting = nil
    }
    func finish() {
        queued = 0
        open?.resume(returning: true); open = nil
        waiting?.resume(returning: true); waiting = nil
    }
}

private struct Desk {
    let approver: Approver
    let audit: AuditStore
    let speech: FakeSpeech
    let voice: VoiceApprovals
    let settings: ConfigFile<RickSettings>
}

private final class Held: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { try? await Task.sleep(for: .seconds(60)); return .deny }
}

@MainActor private func desk(hear: @escaping () -> Bool = { true }, mic: @escaping () -> Bool = { true }, spoken: @escaping (ApprovalRequest) -> Bool = { _ in true }, window: Duration = .seconds(60), timeout: Duration = .seconds(60)) throws -> Desk {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-voice-\(UUID().uuidString).json")
    let settings = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    try settings.update { $0.approvalMode = .askOnce }
    let audit = AuditStore(database: try .inMemory())
    let approver = Approver(settings: settings, presenter: Held(), audit: audit, timeout: timeout, sessionPass: .declined)
    let speech = FakeSpeech()
    let voice = VoiceApprovals(approver: approver, speech: speech, canHear: hear, micFree: mic, isSpoken: spoken, keyLabel: { "Option" }, window: window, recheck: .milliseconds(10))
    voice.start()
    return Desk(approver: approver, audit: audit, speech: speech, voice: voice, settings: settings)
}

private func ask(_ desk: Desk, _ summary: String = "Send the Q3 budget to alex@example.com", risk: Risk = .externalEffect, tool: String = "mail", action: String = "send") -> Task<Void, Error> {
    Task { @MainActor in try await desk.approver.authorize(ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk)) }
}

@MainActor private final class Gate { var open = false }

@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor private func heardWindow(_ desk: Desk) async -> String {
    await until { desk.voice.waitingID != nil }
    return desk.voice.waitingID ?? ""
}

@MainActor
struct VoiceApprovalTests {
    @Test func aRequestThatDidNotComeFromAVoiceTurnIsNeitherReadNorCounted() async throws {
        let d = try desk(spoken: { _ in false })
        let run = ask(d)
        await until { !d.approver.pending.isEmpty }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(d.speech.said.isEmpty && d.voice.status == .idle && d.voice.exchange == nil && d.voice.waitingID == nil)
        d.approver.answer(try #require(d.approver.pending.first).id, .allowOnce, by: .notch)
        try await run.value
    }

    @Test func aClearYesAfterTheReadBackApprovesOnceAndTheAuditSaysVoice() async throws {
        let d = try desk()
        let run = ask(d)
        let id = await heardWindow(d)
        #expect(d.speech.said == ["Send the Q3 budget to alex@example.com. Hold Option and say confirm, or say deny."])
        #expect(d.voice.heard("Confirm.", for: id) == nil)
        try await run.value
        let row = try #require(try await d.audit.recent().first?.entry)
        #expect(row.decision == .allowed && row.decidedBy == "voice" && row.risk == .externalEffect)
        #expect(d.settings.value.alwaysAllow.isEmpty && d.voice.status == .idle)
    }

    @Test func unclearSpeechAsksOnceMoreThenLeavesTheCardPendingWithoutDenying() async throws {
        for said in ["mumble mumble", "yes no", "", "yes, delete everything"] {
            let d = try desk()
            let run = ask(d)
            let id = await heardWindow(d)
            #expect(d.voice.heard(said, for: id) == "Didn't understand. Hold Option and say confirm or no.")
            await until { d.speech.said.count == 2 }
            #expect(d.speech.said.last == "Say confirm or no.", "\(said)")
            #expect(d.voice.waitingID == id && d.approver.pending.map(\.id) == [id], "the same window stays open")
            #expect(d.voice.heard(said, for: id) == "Still not clear, so it stays waiting. Check the screen.")
            #expect(d.speech.said.count == 2 && d.voice.waitingID == id && d.approver.pending.count == 1, "asked only once and still not denied")
            #expect(d.voice.heard("confirm", for: id) == nil, "a clear answer still settles it")
            try await run.value
        }
    }

    @Test func aSpokenNoDeniesWithoutAComplaint() async throws {
        let d = try desk()
        let run = ask(d)
        #expect(d.voice.heard("deny", for: await heardWindow(d)) == nil)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func noSpokenAnswerStopsListeningButLeavesTheApprovalForTheOtherSurfaces() async throws {
        let d = try desk(window: .milliseconds(60))
        let run = ask(d)
        let id = await heardWindow(d)
        await until { d.voice.status == .idle }
        #expect(d.voice.status == .idle && d.approver.pending.map(\.id) == [id], "still pending after the listening window")
        #expect(d.voice.heard("confirm", for: id) == "That was already answered.")
        #expect(d.approver.answer(id, .allowOnce, by: .notch) == .accepted)
        try await run.value
        let row = try #require(try await d.audit.recent().first?.entry)
        #expect(row.decision == .allowed && row.decidedBy == "notch")
    }

    @Test func theApprovalStillExpiresOnItsOwnClockAfterListeningStopped() async throws {
        let d = try desk(window: .milliseconds(30), timeout: .milliseconds(300))
        let run = ask(d)
        await until { d.voice.status == .idle && d.voice.waitingID == nil && !d.speech.said.isEmpty }
        #expect(d.approver.pending.count == 1)
        await #expect(throws: ChatError.self) { try await run.value }
        let row = try #require(try await d.audit.recent().first?.entry)
        #expect(row.decision == .timedOut && row.decidedBy == "timeout")
    }

    @Test func nothingCanApproveWhileTheReadBackIsStillBeingSpoken() async throws {
        let d = try desk()
        d.speech.holdOpen = true
        let run = ask(d)
        await until { !d.speech.said.isEmpty }
        let id = try #require(d.approver.pending.first?.id)
        #expect(d.voice.heard("confirm", for: id) == "That was already answered.")
        #expect(d.approver.pending.count == 1)
        d.speech.finish()
        #expect(await heardWindow(d) == id)
        #expect(d.voice.heard("confirm", for: id) == nil)
        try await run.value
    }

    @Test func theCardCanShowWhatRickSaidAndWhatItHeardUntilTheApprovalSettles() async throws {
        let d = try desk()
        d.speech.holdOpen = true
        let run = ask(d)
        await until { !d.speech.said.isEmpty }
        let request = try #require(d.approver.pending.first?.request)
        #expect(d.voice.exchange?.request == request && d.voice.exchange?.said.contains("Hold Option and say confirm") == true && d.voice.exchange?.heard == nil)
        d.speech.finish()
        let id = await heardWindow(d)
        _ = d.voice.heard("um", for: id)
        #expect(d.voice.exchange?.heard == "um")
        d.approver.answer(id, .deny, by: .notch)
        await #expect(throws: ChatError.self) { try await run.value }
        #expect(d.voice.exchange == nil)
    }

    @Test func aReadBackCutOffByBargeInLeavesTheApprovalToTheOtherSurfaces() async throws {
        let d = try desk(window: .milliseconds(30))
        d.speech.holdOpen = true
        let run = ask(d)
        await until { !d.speech.said.isEmpty }
        d.speech.stop()
        try await Task.sleep(for: .milliseconds(120))
        let id = try #require(d.approver.pending.first?.id)
        #expect(d.voice.waitingID == nil && d.voice.heard("confirm", for: id) == "That was already answered.")
        #expect(d.approver.answer(id, .allowOnce, by: .cli) == .accepted)
        try await run.value
    }

    @Test func aSpeechSynthesizerThatCannotSpeakNeverOpensAVoiceAnswer() async throws {
        let d = try desk(window: .milliseconds(30))
        d.speech.canSpeak = false
        let run = ask(d)
        await until { !d.speech.said.isEmpty }
        try await Task.sleep(for: .milliseconds(120))
        let id = try #require(d.approver.pending.first?.id)
        #expect(d.voice.waitingID == nil)
        d.approver.answer(id, .deny, by: .cli)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func anAnswerFromAnotherSurfaceStopsTheSpeechAndMakesALateYesStale() async throws {
        let d = try desk()
        let run = ask(d)
        let id = await heardWindow(d)
        #expect(d.approver.answer(id, .deny, by: .notch) == .accepted)
        #expect(d.voice.status == .idle && d.speech.stops >= 1)
        #expect(d.voice.heard("confirm", for: id) == "That was already answered.")
        await #expect(throws: ChatError.self) { try await run.value }
        let row = try #require(try await d.audit.recent().first?.entry)
        #expect(row.decision == .denied && row.decidedBy == "notch")
    }

    @Test func aYesAndACommandLineAnswerRacingGiveExactlyOneAnswer() async throws {
        let d = try desk()
        let run = ask(d)
        let id = await heardWindow(d)
        #expect(d.approver.answer(id, .allowOnce, by: .cli) == .accepted)
        #expect(d.voice.heard("confirm", for: id) == "That was already answered.")
        try await run.value
        #expect(try await d.audit.recent().filter { $0.entry.phase == .decided }.count == 1)
    }

    @Test func withoutAWorkingMicrophoneNothingIsReadAndTheApprovalStaysOpen() async throws {
        let d = try desk(hear: { false })
        let run = ask(d)
        await until { !d.approver.pending.isEmpty }
        try await Task.sleep(for: .milliseconds(80))
        #expect(d.speech.said.isEmpty && d.voice.status == .idle)
        d.approver.answer(try #require(d.approver.pending.first?.id), .allowOnce, by: .cli)
        try await run.value
    }

    @Test func aReadBackWaitsWhileTheMicrophoneIsBusyAndPlaysOnceItIsFree() async throws {
        let gate = Gate()
        let d = try desk(mic: { gate.open })
        let run = ask(d)
        let id = try #require(await { await until { !d.approver.pending.isEmpty }; return d.approver.pending.first?.id }())
        try await Task.sleep(for: .milliseconds(80))
        #expect(d.speech.said.isEmpty && d.voice.status == .idle, "nothing is read into an open microphone")
        gate.open = true
        #expect(await heardWindow(d) == id && d.speech.said.count == 1, "the read-back was delayed, not dropped")
        #expect(d.voice.heard("confirm", for: id) == nil)
        try await run.value
    }

    @Test func aReadBackWaitsForVoiceToBeUsableInsteadOfBeingDropped() async throws {
        let gate = Gate()
        let d = try desk(hear: { gate.open })
        let run = ask(d)
        try await Task.sleep(for: .milliseconds(60))
        #expect(d.speech.said.isEmpty)
        gate.open = true
        let id = await heardWindow(d)
        #expect(d.voice.heard("no", for: id) == nil)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func holdingTheKeyDuringAReadBackStopsItAndLeavesTheApprovalToTheOtherSurfaces() async throws {
        let d = try desk()
        d.speech.holdOpen = true
        let run = ask(d)
        await until { !d.speech.said.isEmpty }
        d.voice.interruptReading()
        await until { d.voice.status == .idle }
        let id = try #require(d.approver.pending.first?.id)
        #expect(d.speech.stops == 1 && d.voice.waitingID == nil && d.voice.heard("confirm", for: id) == "That was already answered.")
        d.voice.interruptReading()
        #expect(d.speech.stops == 1, "nothing is reading, so nothing is stopped")
        d.approver.answer(id, .deny, by: .cli)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func aReadBackThatCouldNotBeCompleteCanOnlyBeDeniedByVoice() async throws {
        let d = try desk()
        let run = ask(d, "Run curl -H 'Authorization: Bearer abcdefghijklmnop1234567890' api.example.com", risk: .system, tool: "shell", action: "run")
        let id = await heardWindow(d)
        #expect(d.speech.said.first?.contains("abcdefghijklmnop") == false)
        #expect(d.voice.heard("confirm", for: id) == "I could not read all of it aloud. Check the screen.")
        #expect(d.approver.pending.count == 1)
        #expect(d.voice.heard("deny", for: id) == nil)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func aHardlineActionIsRefusedBeforeAnyReadBackAndNothingCanApproveIt() async throws {
        let d = try desk()
        let run = ask(d, "rm -rf /", risk: .system, tool: "shell", action: "run")
        await #expect(throws: ChatError.self) { try await run.value }
        #expect(d.speech.said.isEmpty && d.approver.pending.isEmpty && d.voice.waitingID == nil)
        #expect(d.voice.heard("confirm", for: "a_000000") == "That was already answered.")
        #expect(d.approver.answer("a_000000", .allowOnce, by: .voice) == .staleApproval)
        let row = try #require(try await d.audit.recent().first?.entry)
        #expect(row.decision == .refused)
    }

    @Test func voiceNeverRemembersAnAnswerEvenWhenAskedTo() async throws {
        let d = try desk()
        let run = ask(d, "Rename the note", risk: .reversibleWrite, tool: "notes", action: "rename")
        await until { !d.approver.pending.isEmpty }
        #expect(d.approver.answer(try #require(d.approver.pending.first?.id), .alwaysAllow, by: .voice) == .accepted)
        try await run.value
        #expect(d.settings.value.alwaysAllow.isEmpty)
    }

    @Test func abandoningLeavesTheApprovalOpenWithoutAVoiceDeadline() async throws {
        let d = try desk(window: .milliseconds(30))
        let run = ask(d)
        let id = await heardWindow(d)
        d.voice.abandon(id)
        try await Task.sleep(for: .milliseconds(120))
        #expect(d.approver.pending.map(\.id) == [id] && d.voice.waitingID == nil)
        d.approver.answer(id, .allowOnce, by: .cli)
        try await run.value
    }

    @Test func queuedApprovalsAreReadOneAtATimeInOrder() async throws {
        let d = try desk()
        let first = ask(d, "Send the first message to ann@example.com")
        let id1 = await heardWindow(d)
        let second = ask(d, "Send the second message to bob@example.com")
        await until { d.approver.pending.count == 2 }
        #expect(d.speech.said.count == 1)
        #expect(d.voice.heard("yes", for: id1) == nil)
        try await first.value
        let id2 = await { await until { d.voice.waitingID != nil && d.voice.waitingID != id1 }; return d.voice.waitingID ?? "" }()
        #expect(d.speech.said.last?.contains("second message") == true && id2 != id1)
        #expect(d.voice.heard("no", for: id2) == nil)
        await #expect(throws: ChatError.self) { try await second.value }
    }

    @Test func cancellingTheAskingTaskClearsTheVoiceWindow() async throws {
        let d = try desk()
        let run = ask(d)
        _ = await heardWindow(d)
        run.cancel()
        await until { d.voice.status == .idle }
        #expect(d.voice.status == .idle && d.approver.pending.isEmpty)
    }
}

@MainActor
struct SpokenReplyTests {
    @Test func aReplyIsSpokenOnlyWhenAVoiceMessageStartedTheRun() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.settled(run: 1, reply: "A typed answer")
        replies.sentByVoice(during: 2)
        replies.settled(run: 1, reply: "Another run")
        replies.settled(run: 2, reply: "The spoken answer")
        replies.settled(run: 2, reply: "Said once")
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["The spoken answer"])
    }

    @Test func aSpokenMessageThatJoinedARunningRunGetsThatRunsReplySpoken() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 5)
        replies.settled(run: 5, reply: "Done with both")
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["Done with both"])
    }

    @Test func aReplyIsNotSpokenWhenVoiceIsOffOrThereIsNothingToSay() async throws {
        let speech = FakeSpeech()
        var on = false
        let replies = SpokenReplies(speech: speech, enabled: { on })
        replies.sentByVoice(during: 1); replies.settled(run: 1, reply: "Hello")
        on = true
        replies.sentByVoice(during: 2); replies.settled(run: 2, reply: nil)
        replies.sentByVoice(during: 3); replies.settled(run: 3, reply: "```\nonly code\n```")
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["a code block"])
    }

    @Test func theTurnTheRunBelongsToLabelsEveryLineQueuedForIt() async throws {
        let speech = FakeSpeech()
        var turn: String? = "task-9"
        let replies = SpokenReplies(speech: speech, enabled: { true }, turn: { turn })
        replies.sentByVoice(during: 1); replies.settled(run: 1, reply: "One. Two.")
        await until { !speech.said.isEmpty }
        #expect(speech.turns.allSatisfy { $0 == "task-9" } && !speech.turns.isEmpty)
        turn = nil
        replies.announce("Later")
        await until { speech.said.last == "Later" }
        #expect(speech.turns.last == .some(nil))
    }

    @Test func theAudioIsWarmedWhenAVoiceTurnStartsAndWhenItsFirstTextArrivesAndNotForTypedRuns() async throws {
        let speech = FakeSpeech()
        var on = true
        let replies = SpokenReplies(speech: speech, enabled: { on })
        replies.feed(run: 1, event: .textSnapshot(text: "typed"))
        #expect(speech.prewarms == 0, "a typed run never warms the audio")
        replies.sentByVoice(during: 2)
        #expect(speech.prewarms == 1)
        replies.feed(run: 2, event: .textSnapshot(text: "Hi"))
        replies.feed(run: 2, event: .textSnapshot(text: "Hi there"))
        #expect(speech.prewarms == 2, "only the first text of the run warms it again")
        on = false
        replies.sentByVoice(during: 3)
        #expect(speech.prewarms == 2, "nothing is warmed while spoken replies are off")
        replies.cutOff()
    }

    @Test func theUserOrANewMessageCutsASpokenReplyOffAndASecondReplaysNothing() async throws {
        let speech = FakeSpeech()
        speech.holdOpen = true
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1); replies.settled(run: 1, reply: "A long answer")
        await until { !speech.said.isEmpty }
        replies.cutOff()
        #expect(speech.stops == 1)
        replies.cutOff()
        #expect(speech.said == ["A long answer"])
    }
}

@MainActor
struct SpokenCueTests {
    private func cue(_ id: Int, at: Int) -> ReplyCue { ReplyCue(action: .point, target: .control(id), at: at) }

    /// A voice run that is saying `text`, with `cues` fed after it. `holdOpen` keeps the audio playing until the test finishes it.
    private func run(_ text: String, cues: [ReplyCue], speech: FakeSpeech = FakeSpeech(), enabled: @escaping () -> Bool = { true }, voice: Bool = true) async -> (replies: SpokenReplies, speech: FakeSpeech, fired: Fired) {
        speech.holdOpen = true
        speech.tracksWords = true
        let fired = Fired()
        let replies = SpokenReplies(speech: speech, enabled: enabled, cuePoll: .milliseconds(5))
        replies.onCue = { fired.cues.append($0) }
        if voice { replies.sentByVoice(during: 1) }
        replies.feed(run: 1, event: .textSnapshot(text: text))
        if voice, enabled(), !text.isEmpty { await until { !speech.said.isEmpty } }
        for cue in cues { replies.feed(run: 1, event: .cue(cue: cue)) }
        return (replies, speech, fired)
    }

    @MainActor final class Fired { var cues: [ReplyCue] = [] }

    private static let text = "First sentence here. Second one now. Third goes last. "

    @Test func aCueFiresWhenTheAudioOfItsSentenceStartsNotBefore() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 20), cue(2, at: 36)])
        try await Task.sleep(for: .milliseconds(30))
        #expect(fired.cues.isEmpty, "queued is not played")
        speech.heard = 0.5
        await until { fired.cues.count == 1 }
        #expect(fired.cues.map(\.target) == [.control(1)])
        speech.heard = 3.2
        await until { fired.cues.count == 2 }
        #expect(fired.cues.map(\.target) == [.control(1), .control(2)], "in reply order, each as its own sentence begins")
        replies.cutOff()
    }

    @Test func aCueKnowsTheSentenceItFollows() async throws {
        let (replies, _, _) = await run(Self.text, cues: [])
        #expect(replies.sentence(endingAt: 20) == "First sentence here.")
        #expect(replies.sentence(endingAt: 36) == "Second one now.")
        #expect(replies.sentence(endingAt: 0) == nil)
        replies.cutOff()
    }

    @Test func aCueInsideASentenceFiresWithThatSentence() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 10)])
        speech.heard = 0.2
        await until { !fired.cues.isEmpty }
        #expect(fired.cues.count == 1)
        replies.cutOff()
    }

    @Test func aCueInSkippedTextFiresWhenTheNextPieceBegins() async throws {
        let list = "Intro line.\n- item one\n- item two\nAfter list. "
        let (replies, speech, fired) = await run(list, cues: [cue(7, at: 33)])
        speech.heard = 0.5
        try await Task.sleep(for: .milliseconds(30))
        #expect(fired.cues.isEmpty, "the intro is playing, the cue is past the list")
        speech.heard = 2.1
        await until { !fired.cues.isEmpty }
        #expect(fired.cues.map(\.target) == [.control(7)])
        replies.cutOff()
    }

    @Test func theRestFireWhenTheAudioDrainsAfterTheRunSettled() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 20), cue(9, at: 500)])
        replies.settled(run: 1, reply: Self.text)
        speech.heard = 0.5
        await until { fired.cues.count == 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(fired.cues.count == 1, "a cue past every piece waits while audio plays")
        speech.finish()
        await until { fired.cues.count == 2 }
        #expect(fired.cues.last?.target == .control(9))
    }

    @Test func aCueThatArrivesAfterTheSettleWithNothingPlayingFiresAtOnce() async throws {
        let speech = FakeSpeech()
        let (replies, _, fired) = await run("", cues: [], speech: speech)
        replies.settled(run: 1, reply: nil)
        replies.feed(run: 1, event: .cue(cue: cue(1, at: 3)))
        #expect(fired.cues.count == 1, "the run is over, so the cue is a text cue")
    }

    @Test func cuttingTheReplyOffDropsTheCuesThatWait() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 20), cue(2, at: 36)])
        replies.cutOff()
        speech.heard = 5
        speech.finish()
        try await Task.sleep(for: .milliseconds(40))
        #expect(fired.cues.isEmpty)
    }

    @Test func aNewVoiceRunDropsTheCuesOfTheOneBefore() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 20)])
        replies.sentByVoice(during: 2)
        speech.heard = 5
        try await Task.sleep(for: .milliseconds(40))
        #expect(fired.cues.isEmpty)
        replies.cutOff()
    }

    @Test func textRunsVoiceOffAndOutputsThatCannotTellFireAtOnce() async throws {
        let typed = await run(Self.text, cues: [cue(1, at: 20)], voice: false)
        #expect(typed.fired.cues.count == 1, "a typed run is not spoken")
        let silent = await run(Self.text, cues: [cue(2, at: 20)], enabled: { false })
        #expect(silent.fired.cues.count == 1, "voice is off")
        let blind = FakeSpeech()
        let (replies, speech, fired) = await run(Self.text, cues: [], speech: blind)
        speech.tracksWords = false
        replies.feed(run: 1, event: .cue(cue: cue(3, at: 20)))
        #expect(fired.cues.count == 1, "no word counts to follow")
        replies.cutOff()
    }

    @Test func aReplyInAnotherLanguageStaysOnScreenWithItsCues() async throws {
        let (replies, speech, fired) = await run(Self.text, cues: [cue(1, at: 36)])
        replies.settled(run: 1, reply: "Esta es una respuesta larga en español que no se puede decir en voz alta con esta voz inglesa. Y otra frase más para que sea claro.")
        #expect(fired.cues.count == 1)
        _ = speech
    }
}

@MainActor private final class Clock {
    var offset = Duration.zero
    let start = ContinuousClock.now
    var now: ContinuousClock.Instant { start + offset }
}

@MainActor
struct StreamedReplyTests {
    private func snapshot(_ text: String) -> RickEvent { .textSnapshot(text: text) }

    private func spoken(_ speech: FakeSpeech) -> String { speech.said.joined(separator: " ") }

    @Test func sentencesAreQueuedInOrderAsTheyComplete() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("First. Second. Thi"))
        await until { speech.said.count == 2 }
        replies.feed(run: 1, event: snapshot("First. Second. Third. Fourth. Fi"))
        replies.feed(run: 1, event: snapshot("First. Second. Third. Fourth. Fifth. "))
        await until { speech.said.count == 5 }
        #expect(speech.said == ["First.", "Second.", "Third.", "Fourth.", "Fifth."])
    }

    @Test func aSteeredRunSpeaksItsFinalSentenceEvenWithoutATerminator() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("Checking now. Two files differ. "))
        await until { !speech.said.isEmpty }
        replies.feed(run: 1, event: .toolStarted(name: "files", id: "1", argument: "read x"))
        replies.feed(run: 1, event: snapshot("Checking now. Two files differ. Beta is clean"))
        replies.settled(run: 1, reply: "Beta is clean")
        await until { speech.said.count == 3 }
        #expect(speech.said.last == "Beta is clean")
    }

    @Test func aQuestionAnnouncementArmsAFollowUpUntilItIsConsumedOrCut() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.announce("Task Sort asks: which folder?", asking: true)
        #expect(replies.asked && !replies.replied)
        replies.consumeFollowUp()
        #expect(!replies.asked)
        replies.announce("Task Sort asks: which folder?", asking: true)
        replies.cutOff()
        #expect(!replies.asked)
    }

    @Test func nothingIsSpokenTwiceWhenTheRunSettles() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("One. Two. Three. "))
        await until { !speech.said.isEmpty }
        replies.settled(run: 1, reply: "One. Two. Three. Four.")
        await until { speech.said.count == 4 }
        #expect(speech.said == ["One.", "Two.", "Three.", "Four."])
        replies.settled(run: 1, reply: "One. Two. Three. Four.")
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said.count == 4)
    }

    @Test func aRunNoSpokenMessageStartedStaysSilentWhileStreamingAndAtTheEnd() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.feed(run: 1, event: snapshot("Typed. Typed too. And more. "))
        replies.settled(run: 1, reply: "Typed. Typed too. And more.")
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said.isEmpty && !replies.isSpeaking)
    }

    @Test func aSentenceStillRunningWhenAToolStartsIsNeverSpoken() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("Let me check"))
        replies.feed(run: 1, event: .toolStarted(name: "web", id: "1", argument: "search x"))
        replies.feed(run: 1, event: snapshot("Let me check\n\nFound it. It is ready. "))
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["Found it.", "It is ready."])
    }

    @Test func aLoneFirstSentenceIsSpokenAtOnce() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("Yes, that works. "))
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["Yes, that works."])
    }

    @Test func cuttingOffFlushesTheQueueStopsTheVoiceAndSilencesTheRestOfTheRun() async throws {
        let speech = FakeSpeech()
        speech.holdOpen = true
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("One. Two. "))
        await until { speech.said.count == 2 }
        #expect(replies.isSpeaking)
        replies.cutOff()
        #expect(speech.stops == 1 && !replies.isSpeaking)
        replies.feed(run: 1, event: snapshot("One. Two. Three. Four. Five. Six. "))
        replies.settled(run: 1, reply: "One. Two. Three. Four. Five. Six.")
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said == ["One.", "Two."], "later sentences are never queued")
    }

    @Test func aRevisedReplyIsNeverReSpokenAndContinuesAfterTheRevision() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("One. Two. Three. "))
        await until { speech.said.count == 3 }
        replies.feed(run: 1, event: snapshot("Uno. Dos. "))
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said == ["One.", "Two.", "Three."], "the revision says nothing until it grows")
        replies.feed(run: 1, event: snapshot("Uno. Dos. Tres. "))
        await until { speech.said.count == 4 }
        #expect(speech.said.last == "Tres.")
    }

    @Test func joiningARunPartWayReadsOnlyWhatComesAfter() async throws {
        let speech = FakeSpeech()
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.feed(run: 3, event: snapshot("Old text. More of it. "))
        replies.sentByVoice(during: 3)
        replies.feed(run: 3, event: snapshot("Old text. More of it. New one. Newer. "))
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["New one.", "Newer."])
    }

    @Test func itReportsSpeakingAndIdleAndAnnouncementsQueueBehindReplies() async throws {
        let speech = FakeSpeech()
        speech.holdOpen = true
        let replies = SpokenReplies(speech: speech, enabled: { true })
        var idles = 0
        replies.onIdle = { idles += 1 }
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: snapshot("One. Two. "))
        await until { speech.said.count == 2 }
        replies.announce("Your task finished.")
        #expect(replies.isSpeaking && idles == 0)
        #expect(speech.said == ["One.", "Two.", "Your task finished."], "an announcement queues behind the reply")
        speech.finish()
        await until { idles == 1 }
        #expect(!replies.isSpeaking && replies.replied)
    }

    @Test func aLongRunSaysItIsStillWorkingAtMostThreeTimesAndNeverOverItsOwnWords() async throws {
        let speech = FakeSpeech()
        let clock = Clock()
        let replies = SpokenReplies(speech: speech, enabled: { true }, progress: { true }, now: { clock.now }, tick: .milliseconds(5))
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: .toolStarted(name: "web", id: "1", argument: "search x"))
        clock.offset = .seconds(2)
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said.isEmpty)
        for (second, count) in [(4, 1), (20, 1), (34, 2), (70, 3), (130, 3), (200, 3)] {
            clock.offset = .seconds(second)
            try await Task.sleep(for: .milliseconds(40))
            #expect(speech.said.count == count, "at \(second)s")
        }
        #expect(Set(speech.said) == ["Still searching the web."] && !replies.replied)
    }

    @Test func progressIsSilentWhenTheSettingIsOffOrTheRunAlreadySpoke() async throws {
        let speech = FakeSpeech()
        let clock = Clock()
        var on = false
        let replies = SpokenReplies(speech: speech, enabled: { true }, progress: { on }, now: { clock.now }, tick: .milliseconds(5))
        replies.sentByVoice(during: 1)
        replies.feed(run: 1, event: .toolStarted(name: "web", id: "1", argument: ""))
        clock.offset = .seconds(25)
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said.isEmpty)
        on = true
        replies.feed(run: 1, event: snapshot("An answer. Another. "))
        await until { !speech.said.isEmpty }
        clock.offset = .seconds(90)
        try await Task.sleep(for: .milliseconds(30))
        #expect(speech.said == ["An answer.", "Another."])
    }
}
