import Foundation
import RCore
import Testing
@testable import Rick

private final class FakeListener: Listener, @unchecked Sendable {
    var says: String
    var failure: DictationError?
    init(says: String = "", failure: DictationError? = nil) { self.says = says; self.failure = failure }
    func start(levels: @escaping @Sendable ([Float]) -> Void) async throws { if let failure { throw failure } }
    func stop() async -> String { says }
}

@MainActor private final class FakeSpeaker: Speaking {
    var finishes = true
    var said: [String] = []
    func say(_ text: String) async -> Bool { said.append(text); return finishes }
    func stop() {}
}

private func card(_ action: String, summary: String = "", tool: String = "mail") -> ApprovalCard {
    ApprovalCard(id: "a_1", taskID: "t_1", tool: tool, action: action, summary: summary, risk: .externalEffect, expiresAt: .distantFuture)
}

@Test @MainActor func voiceAllowsOnlyAfterAWholeCompleteReadBackAndAClearConfirm() async {
    func release(_ card: ApprovalCard, says: String, finishes: Bool = true) async -> Bool? {
        let speaker = FakeSpeaker(); speaker.finishes = finishes
        let voice = VoiceApproval(card: card, dictation: Dictation(listener: FakeListener(says: says)), speaker: speaker)
        await voice.read(); voice.hold()
        return await voice.release(cancelled: false)
    }
    let plain = card("send", summary: "Send email to Alex Chen")
    #expect(await release(plain, says: "confirm") == true)
    #expect(await release(plain, says: "confirm", finishes: false) == false, "a read-back that was cut off cannot be approved")
    let denied = await release(plain, says: "deny")
    let unclear = await release(plain, says: "yes no")
    #expect(denied == false && unclear == false)
    #expect(await release(card("open", summary: "Write /etc/hosts"), says: "confirm") == false, "a path that cannot be said whole is deny only")
    #expect(await release(card("add", summary: "Add routine", tool: "routines"), says: "confirm") == false)
}

@Test @MainActor func aSpokenConfirmAfterTheReadBackAllowsOnce() async {
    let voice = VoiceApproval(card: card("send", summary: "Send the budget"), dictation: Dictation(listener: FakeListener(says: "Confirm.")), speaker: FakeSpeaker())
    await voice.read()
    #expect(voice.step == .ready)
    voice.hold()
    #expect(await voice.release(cancelled: false) == true)
    #expect(voice.step == .heard("Confirm."))
}

@Test @MainActor func anUnclearOrCutOffAnswerIsADenyAndSlidingAwayAnswersNothing() async {
    let unclear = VoiceApproval(card: card("send", summary: "Send the budget"), dictation: Dictation(listener: FakeListener(says: "uh sure")), speaker: FakeSpeaker())
    await unclear.read(); unclear.hold()
    #expect(await unclear.release(cancelled: false) == false)
    #expect(unclear.step == .denied("That was not a clear answer. Denied."))

    let speaker = FakeSpeaker(); speaker.finishes = false
    let cut = VoiceApproval(card: card("send", summary: "Send the budget"), dictation: Dictation(listener: FakeListener(says: "confirm")), speaker: speaker)
    await cut.read(); cut.hold()
    #expect(await cut.release(cancelled: false) == false, "confirm after a read-back that never finished is a deny")

    let slid = VoiceApproval(card: card("send", summary: "Send the budget"), dictation: Dictation(listener: FakeListener(says: "confirm")), speaker: FakeSpeaker())
    await slid.read(); slid.hold()
    #expect(await slid.release(cancelled: true) == nil && slid.step == .ready)
}

@Test @MainActor func aDeniedOrMissingMicrophoneIsSaidPlainlyAndLeavesTheCardOpen() async {
    let dictation = Dictation(listener: FakeListener(failure: .micDenied))
    dictation.begin()
    #expect(await dictation.finish() == "")
    #expect(dictation.state == .unavailable(DictationError.micDenied.localizedDescription) && !dictation.isHeld)
    let voice = VoiceApproval(card: card("send", summary: "Send the budget"), dictation: dictation, speaker: FakeSpeaker())
    await voice.read(); voice.hold()
    #expect(await voice.release(cancelled: false) == nil && voice.step == .idle)
}

@Test @MainActor func holdingKeepsTheWordsOutOfTheScreenUntilReleaseAndSlidingAwayDropsThem() async {
    let dictation = Dictation(listener: FakeListener(says: " find the budget "))
    dictation.begin()
    #expect(await dictation.finish() == "find the budget" && dictation.state == .idle)
    dictation.begin()
    #expect(await dictation.finish(keep: false) == "")
}
