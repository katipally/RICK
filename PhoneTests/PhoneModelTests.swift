import Foundation
import RCore
import RLink
import Testing
@testable import Rick

@Test @MainActor func aReconnectResumesAfterTheLastEventSeen() async {
    let first = FakeLink(), second = FakeLink()
    first.tasks = [TaskRecord(id: "t_1", origin: "phone", goal: "Go", status: .completed, lastSeq: 3)]
    second.tasks = first.tasks
    let dialer = FakeDialer([.success(first), .success(second)])
    let model = pairedModel(dialer)
    model.start()
    #expect(await waitUntil { first.subscribed.contains { $0.task == nil } })
    first.emit(envelope(4, .textDelta(text: "Working")), on: first.subscribed.count - 1)
    #expect(await waitUntil { model.feed.turn("t_1")?.reply.text == "Working" })
    first.drop(first.subscribed.count - 1)
    #expect(await waitUntil(.seconds(8)) { second.subscribed.contains { $0.task == nil } })
    #expect(second.subscribed.first { $0.task == nil }?.since == 4)
    model.stop()
}

@Test @MainActor func aTaskRunningWhenThePhoneOpensIsReplayedFromItsFirstEvent() async {
    let link = FakeLink()
    link.tasks = [TaskRecord(id: "t_9", origin: "phone", goal: "Sort", status: .running, lastSeq: 2)]
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { link.subscribed.contains { $0.task == "t_9" } })
    link.emit(envelope(1, "t_9", .textDelta(text: "A")), on: 0)
    link.emit(envelope(2, "t_9", .textDelta(text: "B")), on: 0)
    #expect(await waitUntil { link.subscribed.contains { $0.task == nil } })
    #expect(model.feed.turn("t_9")?.reply.text == "AB")
    #expect(link.subscribed.first { $0.task == nil }?.since == 2)
    model.stop()
}

@Test @MainActor func aMacThatForgotThePhoneEndsInRevokedAndIsNotRedialed() async {
    let dialer = FakeDialer([.failure(LinkClientError.rejected(.unknownDevice))])
    let model = pairedModel(dialer)
    model.start()
    #expect(await waitUntil { model.link == .revoked })
    try? await Task.sleep(for: .milliseconds(200))
    #expect(dialer.dials == 1)
}

@Test @MainActor func aSleepingMacShowsOfflineAndAMessageWrittenThenWaitsInTheOutbox() async {
    let model = pairedModel(FakeDialer([.failure(LinkClientError.timedOut)]))
    model.start()
    #expect(await waitUntil { if case .offline = model.link { true } else { false } })
    #expect(await model.send("hello") == true)
    #expect(model.outbox.messages.map(\.goal) == ["hello"] && model.notice == nil)
    let id = model.outbox.messages[0].id
    model.cancelWaiting(id)
    #expect(model.outbox.messages.isEmpty)
    model.stop()
}

@Test @MainActor func waitingMessagesGoOutInOrderOnReconnectEachWithItsOwnKeyAndSurviveARestart() async throws {
    let store = MemoryStore()
    let vault = Vault(store: store)
    vault.save(PairedMac(macID: UUID(), name: "Studio", publicKey: Identity().publicKey, endpoints: [Endpoint(host: "10.0.0.2", port: 6768, kind: .lan)], deviceID: UUID()))
    let offline = PhoneModel(vault: vault, dialer: FakeDialer([.failure(LinkClientError.timedOut)]))
    #expect(await offline.send("first"))
    _ = await offline.send("second")
    let link = FakeLink()
    let restarted = PhoneModel(vault: Vault(store: store), dialer: FakeDialer([.success(link)]))
    #expect(restarted.outbox.messages.map(\.goal) == ["first", "second"], "the outbox is read back after the app is relaunched")
    restarted.start()
    #expect(await waitUntil { restarted.outbox.messages.isEmpty })
    let sent = link.sent.compactMap { if case .run(let goal, let key) = $0 { (goal, key) } else { nil } }
    #expect(sent.map(\.0) == ["first", "second"] && Set(sent.compactMap(\.1)).count == 2)
    #expect(Vault(store: store).outbox().messages.isEmpty)
    restarted.stop()
}

@Test @MainActor func aSendWhoseAnswerWasLostIsTriedAgainWithTheSameKeySoTheMacCanKeepItToOnce() async {
    let link = FakeLink()
    link.runFailures = 1
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { model.link == .online(.nearby) })
    #expect(await model.send("once") == true)
    #expect(model.outbox.messages.count == 1, "the link dropped before the answer, so it waits")
    model.stop(); model.start()
    #expect(await waitUntil { model.outbox.messages.isEmpty })
    let keys = link.sent.compactMap { if case .run(_, let key) = $0 { key } else { nil } }
    #expect(keys.count == 2 && keys[0] == keys[1])
    model.stop()
}

@Test @MainActor func aMessageTheMacRefusesIsNotQueuedAndAFullOutboxSaysSo() async {
    let link = FakeLink()
    link.refusal = "The engine is busy."
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { model.link == .online(.nearby) })
    #expect(await model.send("x") == false && model.notice == "Not sent. The engine is busy." && model.outbox.messages.isEmpty)
    model.stop()
    let sleeping = pairedModel(FakeDialer([.failure(LinkClientError.timedOut)]))
    for number in 0..<Outbox.limit { #expect(await sleeping.send("m\(number)")) }
    #expect(await sleeping.send("one too many") == false && sleeping.outbox.messages.count == Outbox.limit)
    #expect(sleeping.notice?.hasPrefix("Too many") == true)
}

@Test @MainActor func anAnswerThatLostTheRaceSaysSoAndNeverAsksToRemember() async {
    let link = FakeLink()
    link.answered = false
    let card = ApprovalCard(id: "a_1", taskID: "t_1", tool: "mail", action: "Send", summary: "", risk: .externalEffect, expiresAt: .distantFuture)
    link.approvals = [card]
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { model.feed.pendingApprovals.count == 1 })
    await model.answer(card, allow: true)
    #expect(model.feed.pendingApprovals.isEmpty)
    #expect(model.notice == "Another device answered first.")
    let decisions = link.sent.compactMap { if case .approve(_, let decision) = $0 { decision } else { nil } }
    #expect(decisions == [.allowOnce])
    model.stop()
}

@Test @MainActor func aWidgetButtonSendsItsMessageAsAChatTurn() async throws {
    let link = FakeLink()
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { if case .online = model.link { true } else { false } })
    let tree = try WidgetTree(json: #"{"type":"col","children":[{"type":"button","text":"Archive","action":"archive"}]}"#)
    let card = WidgetCard(id: "w1", tree: tree, fallback: "")
    await model.press(card, action: "archive", values: [:])
    let message = try #require(card.press("archive"))
    #expect(link.sent.contains { if case .run(message, _) = $0 { true } else { false } })
    model.stop()
}

@Test @MainActor func pairingSpendsTheCodeOnceAndLaterConnectionsUseNone() async throws {
    let link = FakeLink()
    let dialer = FakeDialer([.success(link)])
    let model = PhoneModel(vault: Vault(store: MemoryStore()), dialer: dialer)
    let code = PairingPayload(macID: UUID(), macPublicKey: Identity().publicKey, endpoints: [Endpoint(host: "10.0.0.2", port: 6768, kind: .lan)], offer: PairingOffer()).link
    try await model.pair(with: code)
    #expect(model.mac?.name == "Studio")
    #expect(await waitUntil { dialer.dials >= 2 })
    #expect(dialer.secrets.first??.count == 32)
    #expect(dialer.secrets[1] == nil)
    model.stop()
}

@Test @MainActor func badAndExpiredCodesAreRefusedWithoutDialing() async {
    let dialer = FakeDialer([.success(FakeLink())])
    let model = PhoneModel(vault: Vault(store: MemoryStore()), dialer: dialer)
    await #expect(throws: PairingFailure.self) { try await model.pair(with: "hello") }
    let old = PairingOffer(now: Date(timeIntervalSinceNow: -1000))
    let stale = PairingPayload(macID: UUID(), macPublicKey: Identity().publicKey, endpoints: [], offer: old).link
    await #expect(throws: PairingFailure.self) { try await model.pair(with: stale) }
    #expect(dialer.dials == 0)
    #expect(model.link == .unpaired)
}

@Test func theVaultKeepsOneKeyAndForgetsOnlyTheMac() {
    let vault = Vault(store: MemoryStore())
    let key = vault.identity()?.publicKey
    #expect(key != nil && vault.identity()?.publicKey == key)
    vault.save(PairedMac(macID: UUID(), name: "M", publicKey: Data(), endpoints: [], deviceID: UUID()))
    #expect(vault.mac()?.name == "M")
    vault.forget()
    #expect(vault.mac() == nil && vault.identity()?.publicKey == key)
}

@Test func anAtTokenIsOnlyTheLastWordAndNeverAnEmailAddress() {
    #expect(MentionDraft("find @bud")?.query == "bud")
    #expect(MentionDraft("find @bud")?.head == "find ")
    #expect(MentionDraft("@")?.query == "")
    #expect(MentionDraft("mail alex@work") == nil)
    #expect(MentionDraft("find @bud now") == nil)
}

@Test func pickingARowTypesWhatTheMacSaidToType() {
    let row = LinkMention(group: .files, title: "Q3 Budget.pdf", detail: "~/Documents/Finance", insert: "/Users/me/Documents/Finance/Q3 Budget.pdf")
    #expect(MentionDraft("send @q3")?.applying(row) == "send /Users/me/Documents/Finance/Q3 Budget.pdf ")
}

@Test @MainActor func theAtListComesFromTheMacOverTheLink() async {
    let link = FakeLink()
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { if case .online = model.link { true } else { false } })
    _ = await model.mentions("bud")
    #expect(link.sent.contains(.mentions(query: "bud")))
    model.stop()
}

@Test @MainActor func theScreenIsOffUntilAskedShowsTheNewestFrameAndEndsWithTheLink() async {
    let link = FakeLink()
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { if case .online = model.link { true } else { false } })
    #expect(model.screen == .off && model.screenFrame == nil)
    await model.watchScreen(true)
    #expect(model.screen == .on)
    link.show(ScreenFrame(jpeg: Data([9]), width: 1, height: 1))
    #expect(await waitUntil { model.screenFrame == Data([9]) })
    model.stop()
    #expect(model.screen == .off && model.screenFrame == nil)
}

@Test @MainActor func aScreenTheMacStoppedSaysWhyDropsTheFrameAndOnlyAnAskStartsItAgain() async {
    let link = FakeLink()
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { if case .online = model.link { true } else { false } })
    await model.watchScreen(true)
    link.show(ScreenFrame(jpeg: Data([9]), width: 1, height: 1))
    #expect(await waitUntil { model.screenFrame == Data([9]) })
    link.end(.timedOut)
    #expect(await waitUntil { model.screen == .timedOut && model.screenFrame == nil })
    link.show(ScreenFrame(jpeg: Data([8]), width: 1, height: 1))
    await Task.yield()
    #expect(model.screenFrame == nil, "a late picture does not bring the view back")
    await model.watchScreen(true)
    #expect(model.screen == .on)
    link.show(ScreenFrame(jpeg: Data([7]), width: 1, height: 1))
    #expect(await waitUntil { model.screenFrame == Data([7]) })
    link.end(.needsPermission)
    #expect(await waitUntil { model.screen == .needsPermission && model.screenFrame == nil })
    model.stop()
}

@Test @MainActor func aMacThatMayNotRecordLeavesTheScreenOffWithoutAFrame() async {
    let link = FakeLink()
    link.screenState = .needsPermission
    let model = pairedModel(FakeDialer([.success(link)]))
    model.start()
    #expect(await waitUntil { if case .online = model.link { true } else { false } })
    await model.watchScreen(true)
    #expect(model.screen == .needsPermission && model.screenFrame == nil)
    model.stop()
}

@Test @MainActor func theLockScreenShowsRunningTasksAndTheApprovalThatExpiresFirst() async {
    let link = FakeLink()
    link.tasks = [TaskRecord(id: "t_1", origin: "phone", goal: "Sort Downloads", status: .running), TaskRecord(id: "t_0", origin: "phone", goal: "Done", status: .completed)]
    link.approvals = [ApprovalCard(id: "a_1", taskID: "t_1", tool: "files", action: "Move 3 files?", summary: "secret path", risk: .reversibleWrite, expiresAt: .distantFuture)]
    let model = pairedModel(FakeDialer([.success(link)]))
    #expect(model.activity == nil)
    model.start()
    #expect(await waitUntil { model.activity?.ask != nil })
    #expect(model.activity?.running == 1 && model.activity?.title == "Sort Downloads" && model.activity?.ask?.id == "a_1")
    model.stop()
}

@Test @MainActor func aLockScreenAnswerConnectsAnswersOnceAndHangsUp() async {
    let link = FakeLink()
    let dialer = FakeDialer([.success(link)])
    let model = pairedModel(dialer)
    await model.answer(approval: "a_9", allow: true)
    #expect(link.sent.contains(.approve(id: "a_9", decision: .allowOnce)))
    #expect(!link.sent.contains(.approve(id: "a_9", decision: .alwaysAllow)))
    try? await Task.sleep(for: .milliseconds(100))
    #expect(dialer.dials == 1, "it hangs up and does not redial a link the app never asked to keep")
}

@Test @MainActor func tokensFromDifferentCallbacksMergeIntoOneReport() async {
    let link = FakeLink()
    let model = pairedModel(FakeDialer([.success(link)]))
    model.registerPush(token: "ab12", allowed: true)
    model.registerPush(liveActivity: "cd34")
    model.registerPush(start: "ef56")
    model.start()
    #expect(await waitUntil { link.sent.contains { if case .registerPush(let push) = $0 { push.startToken == "ef56" } else { false } } })
    let report = link.sent.compactMap { if case .registerPush(let push) = $0 { push } else { nil } }.last
    #expect(report?.alertToken == "ab12" && report?.liveActivityToken == "cd34" && report?.allowed == true)
    model.stop()
}

@Test @MainActor func aDirectLinkShowsAsDirectAndItsAddressIsNeverSaved() async {
    let store = MemoryStore()
    let vault = Vault(store: store)
    let saved = Endpoint(host: "10.0.0.2", port: 6768, kind: .lan)
    vault.save(PairedMac(macID: UUID(), name: "Studio", publicKey: Identity().publicKey, endpoints: [saved], deviceID: UUID()))
    let model = PhoneModel(vault: vault, dialer: FakeDialer([.success(FakeLink())], kind: .direct))
    model.start()
    #expect(await waitUntil { model.link == .online(.direct) })
    #expect(Vault(store: store).mac()?.endpoints == [saved], "a direct address belongs to one meeting and is not kept")
    model.stop()
}

@Test func iCloudIsUsedOnlyWhenTheBuildCarriesTheContainer() {
    let full: [String: Any] = ["com.apple.developer.icloud-services": ["CloudKit"], "com.apple.developer.icloud-container-identifiers": [Relay.containerID]]
    #expect(ICloud.configured(by: full))
    #expect(!ICloud.configured(by: nil) && !ICloud.configured(by: [:]))
    #expect(!ICloud.configured(by: ["com.apple.developer.icloud-services": ["CloudKit"]]))
    #expect(!ICloud.configured(by: ["com.apple.developer.icloud-services": ["CloudKit"], "com.apple.developer.icloud-container-identifiers": ["iCloud.other"]]))
}
