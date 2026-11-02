import CryptoKit
import Foundation
import RCore
import Testing
@testable import RLink

@Suite struct PushTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theProviderTokenIsSignedByTheKeyAndReusedForFortyMinutes() throws {
        let key = P256.Signing.PrivateKey()
        var token = try #require(ProviderToken(pem: key.pemRepresentation, keyID: "ABCDE12345", teamID: "FGHIJ67890"))
        let jwt = try token.jwt(at: now)
        let parts = jwt.split(separator: ".").map(String.init)
        #expect(parts.count == 3 && String(decoding: Data(base64URL: parts[0]) ?? Data(), as: UTF8.self) == #"{"alg":"ES256","kid":"ABCDE12345"}"#)
        let raw = try #require(Data(base64URL: parts[2]))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        #expect(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        #expect(try token.jwt(at: now.addingTimeInterval(2399)) == jwt)
        #expect(try token.jwt(at: now.addingTimeInterval(2401)) != jwt)
    }

    @Test func aBadKeyOrIdentifierMakesNoToken() {
        #expect(ProviderToken(pem: "nonsense", keyID: "ABCDE12345", teamID: "FGHIJ67890") == nil)
        #expect(ProviderToken(pem: P256.Signing.PrivateKey().pemRepresentation, keyID: "short", teamID: "FGHIJ67890") == nil)
    }

    @Test func anAlertIsAHighPriorityPushWithItsOwnCollapseIdAndNoOtherPath() throws {
        let alert = AlertPush(kind: .approval, title: String(repeating: "t", count: 500), body: "Move report.pdf", taskID: "t1", approval: "a_1")
        let request = try APNs.alertRequest(deviceToken: "ab12", jwt: "J", bundleID: "com.rick.mobile", alert: alert, sandbox: true, now: now)
        #expect(request.url?.absoluteString == "https://api.sandbox.push.apple.com/3/device/ab12")
        #expect(request.value(forHTTPHeaderField: "apns-push-type") == "alert" && request.value(forHTTPHeaderField: "apns-topic") == "com.rick.mobile")
        #expect(request.value(forHTTPHeaderField: "apns-collapse-id") == alert.id.uuidString && request.value(forHTTPHeaderField: "apns-priority") == "10")
        #expect(request.value(forHTTPHeaderField: "apns-expiration") == String(1_800_000_000 + 86_400) && request.value(forHTTPHeaderField: "authorization") == "bearer J")
        let sent = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["approvalID"] as? String == "a_1" && alert.title.count == AlertPush.titleLimit)
        for bad in ["../x", "ab 12", "", "zz", String(repeating: "a", count: 257)] {
            #expect(throws: URLError.self) { try APNs.alertRequest(deviceToken: bad, jwt: "J", bundleID: "b", alert: alert, sandbox: false, now: now) }
        }
    }

    @Test func aRetractIsASilentBackgroundPush() throws {
        let id = UUID()
        let request = try APNs.retractRequest(deviceToken: "ab12", jwt: "J", bundleID: "b", ids: [id], sandbox: false, now: now)
        #expect(request.url?.host == "api.push.apple.com" && request.value(forHTTPHeaderField: "apns-push-type") == "background" && request.value(forHTTPHeaderField: "apns-priority") == "5")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(id.uuidString))
    }

    @Test func aLiveActivityPushCarriesTheStateAndOnlyAStartNamesTheAttributes() throws {
        let state = try #require(RunActivity(goals: ["Sort Downloads"], asks: []))
        func json(_ event: APNs.LiveActivityEvent) throws -> (URLRequest, [String: Any]) {
            let request = try APNs.liveActivityRequest(deviceToken: "ab12", jwt: "J", bundleID: "com.rick.phone", event: event, state: state, sandbox: true, now: now)
            let root = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            return (request, try #require(root["aps"] as? [String: Any]))
        }
        let (update, aps) = try json(.update)
        #expect(update.value(forHTTPHeaderField: "apns-push-type") == "liveactivity" && update.value(forHTTPHeaderField: "apns-topic") == "com.rick.phone.push-type.liveactivity")
        #expect(aps["event"] as? String == "update" && aps["attributes-type"] == nil && aps["stale-date"] as? Int == 1_800_003_600)
        #expect((aps["content-state"] as? [String: Any])?["title"] as? String == "Sort Downloads")
        let (_, start) = try json(.start)
        #expect(start["attributes-type"] as? String == "RickActivityAttributes" && start["alert"] != nil)
        let (_, end) = try json(.end)
        #expect(end["dismissal-date"] as? Int == 1_800_000_000 && end["stale-date"] == nil)
    }

    @Test func theActivityShowsTheNewestGoalAndTheApprovalThatExpiresFirstWithoutItsSummary() throws {
        let soon = ApprovalCard(id: "a_1", taskID: "t1", tool: "mail", action: "Send email?", summary: "To alex@example.com", risk: .externalEffect, expiresAt: now.addingTimeInterval(10))
        let later = ApprovalCard(id: "a_0", taskID: "t1", tool: "mail", action: "Delete?", summary: "", risk: .destructive, expiresAt: now.addingTimeInterval(20))
        let state = try #require(RunActivity(goals: ["old", "new"], asks: [later, soon]))
        #expect(state.running == 2 && state.title == "new" && state.ask?.id == "a_1")
        #expect(!String(decoding: try JSONEncoder().encode(state), as: UTF8.self).contains("alex"))
        #expect(RunActivity(goals: [], asks: []) == nil)
        #expect(RunActivity(goals: [String(repeating: "x", count: 500)], asks: [])?.title.count == RunActivity.textLimit)
    }

    @Test func theTrackerFollowsTasksAndApprovalsAndEndsWhenNothingIsLeft() throws {
        var tracker = RunActivityTracker()
        func apply(_ seq: UInt64, _ task: String, _ event: RickEvent) { tracker.apply(EventEnvelope(seq: seq, taskID: task, turnID: nil, event: event)) }
        apply(1, "t1", .taskCreated(goal: "one", origin: "cli"))
        apply(2, "t2", .taskCreated(goal: "two", origin: "cli"))
        #expect(tracker.state?.running == 2 && tracker.state?.title == "two")
        apply(3, "t2", .approvalRequested(id: "a_1", tool: "files", action: "Move?", summary: "", risk: .reversibleWrite, expiresAt: now))
        #expect(tracker.state?.ask?.id == "a_1")
        apply(4, "t2", .approvalResolved(id: "a_1", decision: .deny, by: .notch))
        apply(5, "t2", .taskStatus(status: .failed, reason: nil))
        apply(6, "t1", .turnEnded(status: .completed, outcome: .completed))
        #expect(tracker.state == nil)
        apply(7, "t1", .textDelta(text: "x"))
        #expect(tracker.state == nil, "an event that changes nothing leaves the state alone")
    }

    @Test func appleAnswersMapToWhatTheMacShouldDo() {
        func reason(_ text: String) -> Data { Data(#"{"reason":"\#(text)"}"#.utf8) }
        #expect(APNs.reply(status: 200, body: Data()) == .sent && APNs.reply(status: 410, body: Data()) == .gone)
        #expect(APNs.reply(status: 400, body: reason("BadDeviceToken")) == .badToken)
        #expect(APNs.reply(status: 0, body: Data()) == .retry && APNs.reply(status: 503, body: Data()) == .retry)
        if case .expired = APNs.reply(status: 403, body: reason("ExpiredProviderToken")) {} else { Issue.record("expired") }
        if case .auth = APNs.reply(status: 403, body: reason("Forbidden")) {} else { Issue.record("auth") }
        #expect(APNs.reply(status: 400, body: reason("PayloadEmpty")) == .rejected("PayloadEmpty"))
    }
}

private extension Data {
    init?(base64URL text: String) {
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        self.init(base64Encoded: b64)
    }
}
