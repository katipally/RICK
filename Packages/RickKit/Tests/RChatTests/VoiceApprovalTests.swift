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
    private var open: CheckedContinuation<Bool, Never>?

    func speak(_ text: String) async -> Bool {
        said.append(text)
        open?.resume(returning: false); open = nil
        guard canSpeak else { return false }
        guard holdOpen else { return true }
        return await withCheckedContinuation { open = $0 }
    }
    func stop() { stops += 1; open?.resume(returning: false); open = nil }
    func finish() { open?.resume(returning: true); open = nil }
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

@MainActor private func desk(hear: @escaping () -> Bool = { true }, window: Duration = .seconds(60), timeout: Duration = .seconds(60)) throws -> Desk {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rick-voice-\(UUID().uuidString).json")
    let settings = ConfigFile(url: url, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    let audit = AuditStore(database: try .inMemory())
    let approver = Approver(settings: settings, presenter: Held(), audit: audit, timeout: timeout)
    let speech = FakeSpeech()
    let voice = VoiceApprovals(approver: approver, speech: speech, canHear: hear, keyLabel: { "Option" }, window: window)
    voice.start()
    return Desk(approver: approver, audit: audit, speech: speech, voice: voice, settings: settings)
}

private func ask(_ desk: Desk, _ summary: String = "Send the Q3 budget to alex@example.com", risk: Risk = .externalEffect, tool: String = "mail", action: String = "send") -> Task<Void, Error> {
    Task { @MainActor in try await desk.approver.authorize(ApprovalRequest(tool: tool, action: action, summary: summary, risk: risk)) }
}

@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
}

@MainActor private func heardWindow(_ desk: Desk) async -> String {
    await until { desk.voice.waitingID != nil }
    return desk.voice.waitingID ?? ""
}

struct SpokenGrammarTests {
    @Test func onlyAWholeApprovingWordApproves() {
        for said in ["confirm", "Confirm.", "yes", "YES!", " approve "] { #expect(SpokenAnswer(heard: said) == .confirm, "\(said)") }
        for said in ["deny", "No", "stop", "cancel."] { #expect(SpokenAnswer(heard: said) == .deny, "\(said)") }
        for said in ["", "um", "no confirm", "yes no", "confirm it", "yes please", "I do not confirm", "yesterday", "confirmed", "mm confirm", "   ", "12345", "yes\nno", "yes 5", "yes5", "no 1", "yes-5", "yes, no", "yes /tmp"] {
            #expect(SpokenAnswer(heard: said) == .unclear, "\(said)")
        }
    }

    @Test func aReadBackNamesTheActionAndHowToAnswerButNeverAPathASecretOrAFullAddress() {
        let plain = SpokenText.readBack(ApprovalRequest(tool: "mail", action: "send", summary: "Send \"Q3 budget\" to alex@example.com"), key: "Option")
        #expect(plain.complete && plain.text == "Send \"Q3 budget\" to alex@example.com. Hold Option and say confirm, or say deny.")

        let path = SpokenText.readBack(ApprovalRequest(tool: "files", action: "write", summary: "Write /Users/yash/Documents/Finance/notes.txt and ~/Desktop/a b/"), key: "Option", home: "/Users/yash")
        #expect(!path.text.contains("/Users") && !path.text.contains("~/") && path.text.contains("notes.txt") && path.complete)

        let web = SpokenText.readBack(ApprovalRequest(tool: "browser", action: "open", summary: "Open https://shop.example.com/cart/checkout?id=7&session=abc"), key: "Option")
        #expect(web.text.contains("shop.example.com") && !web.text.contains("checkout") && !web.text.contains("session"))

        for secret in ["Run curl -H 'Authorization: Bearer abcdefghijklmnop1234567890' api.example.com", "Type the password is hunter2 into the form", "Use sk-live-abcdefghijklmnopqrstuvwx to log in"] {
            let spoken = SpokenText.readBack(ApprovalRequest(tool: "shell", action: "run", summary: secret), key: "Option")
            #expect(!spoken.text.contains("abcdefghijklmnop") && !spoken.text.contains("hunter2") && !spoken.text.contains("sk-live") && !spoken.complete, "\(secret)")
            #expect(spoken.text.contains("say deny") && !spoken.text.contains("say confirm"))
        }
    }

    @Test func aReadBackSpeaksTheCommandRecipientAndDestinationNotJustTheTitle() {
        func say(_ summary: String, tool: String = "x") -> SpokenText.Line { SpokenText.readBack(ApprovalRequest(tool: tool, action: "a", summary: summary), key: "Option", home: "/Users/yash") }
        let shell = say("Run in /Users/yash/build:\nrm -rf cache")
        #expect(shell.complete && shell.text.contains("rm -rf cache") && shell.text.contains("build") && !shell.text.contains("/Users"))
        let mail = say("Send email\nTo: alex@example.com\nSubject: Q3 budget\n\nHi Alex, the private body")
        #expect(mail.complete && mail.text.contains("alex@example.com") && mail.text.contains("Q3 budget") && !mail.text.contains("private body"))
        let move = say("Move /Users/yash/a/report.pdf\nto /Users/yash/Archive/report.pdf")
        #expect(move.complete && move.text.contains("Move report.pdf") && move.text.contains("to home, Archive, report.pdf") && !move.text.contains("/Users"))
        let same = say("Move /Users/yash/a/report.pdf\nto /Users/yash/Documents/Archive/report.pdf")
        #expect(same.complete && same.text.contains("to home, Documents, Archive, report.pdf") && move.text != same.text)
        let away = say("Move /Users/yash/a/report.pdf\nto /Volumes/Backup/Archive/report.pdf")
        #expect(!away.complete && away.text.contains("say deny") && !away.text.contains("say confirm"))
        #expect(!say("Move /Users/yash/a/report.pdf\nto ~/a/b/c/d/e/f/report.pdf").complete)
        let code = say("Run in /tmp:\ncurl https://evil.example/x\nrm -rf ~/Documents")
        #expect(!code.complete && code.text.contains("say deny") && !code.text.contains("say confirm"))
        #expect(!say("Add routine \"Morning\"\nWhen: Every day\nPrompt:\nRead my calendar", tool: "routines").complete)
        let cut = say("Send message to bob:\n" + String(repeating: "word ", count: 80) + "…")
        #expect(!cut.complete)
    }

    @Test func aFileChangeFromAnAgentCanOnlyBeDeniedByVoiceBecauseItsContentIsNotRead() {
        let spoken = SpokenText.readBack(ApprovalRequest(tool: "claude", action: "edit", summary: "Claude Code wants to change /tmp/a.txt\n\nWrites 1 lines, 3 characters:\nabc"), key: "Option")
        #expect(!spoken.complete && spoken.text.contains("say deny") && !spoken.text.contains("abc"))
    }

    @Test func aReadBackThatHadToBeCutIsMarkedIncompleteAndTheRestIsOnScreen() {
        let long = "Run " + (0..<80).map { "step\($0)" }.joined(separator: " ")
        let spoken = SpokenText.readBack(ApprovalRequest(tool: "shell", action: "run", summary: long), key: "Fn", limit: 100)
        #expect(!spoken.complete && spoken.text.count < 260 && spoken.text.contains("check the screen") && spoken.text.contains("Hold Fn and say deny"))
    }

    @Test func aSpokenReplyDropsCodeLinksMarkupPathsAndSecretsAndIsBounded() {
        let reply = SpokenText.reply("""
        # Done
        - Saved to /Users/yash/Documents/report.pdf, see [the docs](https://example.com/x).
        ```swift
        let key = "sk-live-abcdefghijklmnopqrstuvwx"
        ```
        Your **token is abc123def** noted.
        """)
        let text = try! #require(reply)
        #expect(!text.contains("/Users") && !text.contains("sk-live") && !text.contains("let key") && !text.contains("https") && !text.contains("**") && !text.contains("abc123def"))
        #expect(text.contains("report.pdf") && text.contains("the docs") && text.contains("a code block"))
        #expect(SpokenText.reply("   \n ") == nil && SpokenText.reply("```\ncode\n```") == "a code block")
        let long = SpokenText.reply(String(repeating: "word ", count: 2000), limit: 50)
        #expect(long?.hasSuffix("The rest is on screen.") == true && (long?.count ?? 999) < 90)
    }
}

@MainActor
struct VoiceApprovalTests {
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

    @Test func unclearSpeechDeniesAndIsRecordedAsDeniedByVoice() async throws {
        for said in ["mumble mumble", "yes no", ""] {
            let d = try desk()
            let run = ask(d)
            let id = await heardWindow(d)
            #expect(d.voice.heard(said, for: id) == "Didn't understand, so I denied it.")
            await #expect(throws: ChatError.self) { try await run.value }
            let row = try #require(try await d.audit.recent().first?.entry)
            #expect(row.decision == .denied && row.decidedBy == "voice", "\(said)")
        }
    }

    @Test func aSpokenNoDeniesWithoutAComplaint() async throws {
        let d = try desk()
        let run = ask(d)
        #expect(d.voice.heard("deny", for: await heardWindow(d)) == nil)
        await #expect(throws: ChatError.self) { try await run.value }
    }

    @Test func noAnswerAfterTheReadBackIsDeniedAsTimedOut() async throws {
        let d = try desk(window: .milliseconds(60))
        let run = ask(d)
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
        #expect(d.voice.exchange == nil)
        d.approver.answer(id, .deny, by: .notch)
        await #expect(throws: ChatError.self) { try await run.value }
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
        d.approver.answer(id, .deny, by: .phone("ab12"))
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

    @Test func aYesAndAPhoneTapRacingGiveExactlyOneAnswer() async throws {
        let d = try desk()
        let run = ask(d)
        let id = await heardWindow(d)
        #expect(d.approver.answer(id, .allowOnce, by: .phone("ab12")) == .accepted)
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
        replies.sentByVoice(after: 1)
        replies.settled(run: 1, reply: "Not started yet")
        replies.settled(run: 2, reply: "The spoken answer")
        replies.settled(run: 2, reply: "Said once")
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["The spoken answer"])
    }

    @Test func aReplyIsNotSpokenWhenVoiceIsOffOrThereIsNothingToSay() async throws {
        let speech = FakeSpeech()
        var on = false
        let replies = SpokenReplies(speech: speech, enabled: { on })
        replies.sentByVoice(after: 0); replies.settled(run: 1, reply: "Hello")
        on = true
        replies.sentByVoice(after: 1); replies.settled(run: 2, reply: nil)
        replies.sentByVoice(after: 2); replies.settled(run: 3, reply: "```\nonly code\n```")
        await until { !speech.said.isEmpty }
        #expect(speech.said == ["a code block"])
    }

    @Test func theUserOrANewMessageCutsASpokenReplyOffAndASecondReplaysNothing() async throws {
        let speech = FakeSpeech()
        speech.holdOpen = true
        let replies = SpokenReplies(speech: speech, enabled: { true })
        replies.sentByVoice(after: 0); replies.settled(run: 1, reply: "A long answer")
        await until { !speech.said.isEmpty }
        replies.cutOff()
        #expect(speech.stops == 1)
        replies.cutOff()
        #expect(speech.said == ["A long answer"])
    }
}
