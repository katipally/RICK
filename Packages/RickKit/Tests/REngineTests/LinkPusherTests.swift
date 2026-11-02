import CryptoKit
import Foundation
import os
import RCore
import RLink
import Testing
@testable import REngine

private final class Sent: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [URLRequest]())
    private let status: Int
    init(status: Int = 200) { self.status = status }
    var requests: [URLRequest] { state.withLock { $0 } }
    var transport: LinkPusher.Transport { { [self] request in state.withLock { $0.append(request) }; return (status, Data()) } }
}

private func pusher(_ sent: Sent, key: Bool, token: String? = "ab12cd") -> (LinkPusher, LinkStore, UUID) {
    let store = LinkStore(directory: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lp" + UUID().uuidString.prefix(6), isDirectory: true))
    let id = UUID()
    store.update { book in
        _ = book.register(id: id, name: "P", publicKey: Identity().publicKey)
        _ = book.report(id, PushRegistration(alertToken: token, sandbox: true), at: .now)
    }
    let secrets = MemorySecrets()
    if key, let data = try? JSONEncoder().encode(APNsSettings(pem: P256.Signing.PrivateKey().pemRepresentation, keyID: "ABCDE12345", teamID: "FGHIJ67890", bundleID: "com.rick.mobile")) { secrets.write(data, account: "apns") }
    return (LinkPusher(store: store, secrets: secrets, send: sent.transport), store, id)
}

private func approval(_ id: String) -> EventEnvelope {
    EventEnvelope(seq: 1, taskID: "t1", turnID: nil, event: .approvalRequested(id: id, tool: "files", action: "move", summary: "Move report.pdf", risk: .externalEffect, expiresAt: .now.addingTimeInterval(600)))
}

@Test func withoutAKeyNothingIsSentAndTheStatusSaysWhy() async {
    let sent = Sent()
    let (pusher, _, _) = pusher(sent, key: false)
    await pusher.handle(approval("a_1")) { _ in nil }
    #expect(sent.requests.isEmpty)
    let status = await pusher.status
    #expect(!status.ok && status.text.contains("no APNs key") && status.text.contains("rick pair apns"))
}

@Test func anApprovalAlertsEachPhoneWithATokenAndAnswerRetractsIt() async throws {
    let sent = Sent()
    let (pusher, _, _) = pusher(sent, key: true)
    await pusher.handle(approval("a_1")) { _ in nil }
    let alert = try #require(sent.requests.first)
    #expect(sent.requests.count == 1 && alert.url?.host == "api.sandbox.push.apple.com" && alert.value(forHTTPHeaderField: "apns-push-type") == "alert")
    await pusher.handle(EventEnvelope(seq: 2, taskID: "t1", turnID: nil, event: .approvalResolved(id: "a_1", decision: .allowOnce, by: .notch))) { _ in nil }
    #expect(sent.requests.count == 2 && sent.requests[1].value(forHTTPHeaderField: "apns-push-type") == "background")
    await pusher.handle(EventEnvelope(seq: 3, taskID: "t1", turnID: nil, event: .approvalResolved(id: "a_1", decision: .allowOnce, by: .notch))) { _ in nil }
    #expect(sent.requests.count == 2, "an approval that was never alerted, or already retracted, sends nothing")
    #expect(await pusher.status.ok)
}

@Test func aPhoneWithAlertsOffOrNoTokenIsNeverPushed() async {
    let sent = Sent()
    let (silent, store, id) = pusher(sent, key: true, token: nil)
    await silent.handle(approval("a_1")) { _ in nil }
    store.update { book in _ = book.report(id, PushRegistration(alertToken: "ab12", sandbox: true, allowed: false), at: .now.addingTimeInterval(5)) }
    await silent.handle(approval("a_2")) { _ in nil }
    #expect(sent.requests.isEmpty)
}

@Test func onlyAPhonesOwnTaskEndingAlertsAndAGoneTokenIsForgotten() async throws {
    let sent = Sent(status: 410)
    let (pusher, store, id) = pusher(sent, key: true)
    let done = EventEnvelope(seq: 1, taskID: "t1", turnID: nil, event: .taskStatus(status: .completed, reason: nil))
    await pusher.handle(done) { _ in "cli:ttys001" }
    #expect(sent.requests.isEmpty)
    await pusher.handle(done) { _ in "phone:ab12cd34" }
    #expect(sent.requests.count == 1)
    #expect(store.device(id)?.push?.alertToken == nil, "Apple said gone, so the token is dropped")
}

@Test func aKeyAppleRefusesIsReportedNotHidden() async {
    let sent = Sent(status: 403)
    let (pusher, _, _) = pusher(sent, key: true)
    await pusher.handle(approval("a_1")) { _ in nil }
    let status = await pusher.status
    #expect(!status.ok && !status.text.isEmpty)
}

@Test func aRunningTaskUpdatesOrStartsEachPhonesLiveActivityAndItsEndEndsIt() async throws {
    let sent = Sent()
    let (pusher, store, id) = pusher(sent, key: true, token: nil)
    store.update { _ = $0.report(id, PushRegistration(startToken: "5747", sandbox: true), at: .now) }
    func created(_ seq: UInt64) -> EventEnvelope { EventEnvelope(seq: seq, taskID: "t1", turnID: nil, event: .taskCreated(goal: "Sort Downloads", origin: "cli")) }
    await pusher.handle(created(1)) { _ in nil }
    func event(_ request: URLRequest?) throws -> String? { ((try JSONSerialization.jsonObject(with: request?.httpBody ?? Data()) as? [String: Any])?["aps"] as? [String: Any])?["event"] as? String }
    #expect(sent.requests.count == 1 && sent.requests[0].value(forHTTPHeaderField: "apns-push-type") == "liveactivity")
    #expect(try event(sent.requests[0]) == "start")
    store.update { _ = $0.report(id, PushRegistration(liveActivityToken: "ac71", startToken: "5747", sandbox: true), at: .now.addingTimeInterval(5)) }
    await pusher.handle(approval("a_1")) { _ in nil }
    #expect(sent.requests.contains { $0.url?.lastPathComponent == "ac71" && (try? event($0)) == "update" })
    await pusher.handle(created(1)) { _ in nil }
    let count = sent.requests.count
    await pusher.handle(EventEnvelope(seq: 9, taskID: "t1", turnID: nil, event: .textDelta(text: "x"))) { _ in nil }
    #expect(sent.requests.count == count, "text changes nothing the activity shows")
    await pusher.handle(EventEnvelope(seq: 10, taskID: "t1", turnID: nil, event: .approvalResolved(id: "a_1", decision: .allowOnce, by: .notch))) { _ in nil }
    await pusher.handle(EventEnvelope(seq: 11, taskID: "t1", turnID: nil, event: .taskStatus(status: .completed, reason: nil))) { _ in nil }
    #expect(try event(sent.requests.last { $0.value(forHTTPHeaderField: "apns-push-type") == "liveactivity" }) == "end")
}

@Test func withoutAKeyNoLiveActivityPushIsSent() async {
    let sent = Sent()
    let (pusher, store, id) = pusher(sent, key: false, token: nil)
    store.update { _ = $0.report(id, PushRegistration(liveActivityToken: "ac71", sandbox: true), at: .now) }
    await pusher.handle(EventEnvelope(seq: 1, taskID: "t1", turnID: nil, event: .taskCreated(goal: "g", origin: "cli"))) { _ in nil }
    #expect(sent.requests.isEmpty)
}
