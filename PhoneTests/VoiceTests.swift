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

@Test func onlyOneApprovingWordApprovesAndAnythingElseIsNotAYes() {
    #expect(SpokenAnswer(heard: "Confirm.") == .confirm && SpokenAnswer(heard: " yes ") == .confirm)
    #expect(SpokenAnswer(heard: "deny") == .deny && SpokenAnswer(heard: "Stop!") == .deny)
    for heard in ["no confirm", "yes no", "confirm it", "", "maybe"] { #expect(SpokenAnswer(heard: heard) != .confirm, "\(heard)") }
    #expect(SpokenAnswer(heard: "confirm confirm") == .unclear)
}

@Test func theReadBackSaysTheActionAndOnlyAShortPlainCardIsCompleteEnoughToApprove() {
    let plain = ReadBack(card("Send email to Alex Chen?", summary: "Subject: Q3 budget numbers. Attached: Q3 Budget.pdf\n\nthe long body"))
    #expect(plain.complete && plain.text.hasPrefix("Send email to Alex Chen?. Subject") && plain.text.hasSuffix("say confirm, or say deny."))
    #expect(!plain.text.contains("long body"))
    for risky in [card("Move?", summary: "/Users/me/Documents/report.pdf"), card("Open?", summary: "https://example.com/x"), card("Run?", summary: String(repeating: "word ", count: 80)), card("Run?", summary: "key sk_live_0123456789abcdefghijklmnop"), card("Add", tool: "routines")] {
        let said = ReadBack(risky)
        #expect(!said.complete && said.text.contains("say deny to stop it") && !said.text.contains("say confirm"))
    }
}

@Test func voiceAllowsOnlyAfterAWholeCompleteReadBackAndAClearConfirm() {
    let whole = ReadBack(card("Send?"))
    #expect(whole.decision(for: .confirm, heardAll: true))
    #expect(!whole.decision(for: .confirm, heardAll: false), "a read-back that was cut off cannot be approved")
    #expect(!whole.decision(for: .unclear, heardAll: true) && !whole.decision(for: .deny, heardAll: true))
    #expect(!ReadBack(card("Open", summary: "/etc/hosts")).decision(for: .confirm, heardAll: true))
}

@Test @MainActor func aSpokenConfirmAfterTheReadBackAllowsOnce() async {
    let voice = VoiceApproval(card: card("Send?"), dictation: Dictation(listener: FakeListener(says: "Confirm.")), speaker: FakeSpeaker())
    await voice.read()
    #expect(voice.step == .ready)
    voice.hold()
    #expect(await voice.release(cancelled: false) == true)
    #expect(voice.step == .heard("Confirm."))
}

@Test @MainActor func anUnclearOrCutOffAnswerIsADenyAndSlidingAwayAnswersNothing() async {
    let unclear = VoiceApproval(card: card("Send?"), dictation: Dictation(listener: FakeListener(says: "uh sure")), speaker: FakeSpeaker())
    await unclear.read(); unclear.hold()
    #expect(await unclear.release(cancelled: false) == false)
    #expect(unclear.step == .denied("That was not a clear answer. Denied."))

    let speaker = FakeSpeaker(); speaker.finishes = false
    let cut = VoiceApproval(card: card("Send?"), dictation: Dictation(listener: FakeListener(says: "confirm")), speaker: speaker)
    await cut.read(); cut.hold()
    #expect(await cut.release(cancelled: false) == false, "confirm after a read-back that never finished is a deny")

    let slid = VoiceApproval(card: card("Send?"), dictation: Dictation(listener: FakeListener(says: "confirm")), speaker: FakeSpeaker())
    await slid.read(); slid.hold()
    #expect(await slid.release(cancelled: true) == nil && slid.step == .ready)
}

@Test @MainActor func aDeniedOrMissingMicrophoneIsSaidPlainlyAndLeavesTheCardOpen() async {
    let dictation = Dictation(listener: FakeListener(failure: .micDenied))
    dictation.begin()
    #expect(await dictation.finish() == "")
    #expect(dictation.state == .unavailable(DictationError.micDenied.localizedDescription) && !dictation.isHeld)
    let voice = VoiceApproval(card: card("Send?"), dictation: dictation, speaker: FakeSpeaker())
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
