import CryptoKit
import Foundation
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
