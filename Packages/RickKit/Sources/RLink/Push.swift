import CryptoKit
import Foundation

public enum APNsReply: Equatable, Sendable {
    case sent
    /// The phone's token is no longer valid, so nothing more is sent to it.
    case gone
    /// Apple does not take this token on the host it was sent to: the phone's build and the key disagree about sandbox or production.
    case badToken
    /// Apple is busy or asked for fewer requests; try again later.
    case retry
    /// Apple does not accept the key; the text says what to check.
    case auth(String)
    /// Apple does not accept the provider token, which signing a new one may mend once the cached one is old enough for Apple to take a replacement.
    case expired(String)
    case rejected(String)
}

/// Something the person should hear about on the phone. The Mac sends it straight to Apple, so `title` and `body` are the text the phone shows.
public struct AlertPush: Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case approval, input, finished, failed

        /// What needs the person stays a day; an outcome they only glance at goes sooner.
        public var lifetime: TimeInterval { self == .approval || self == .input || self == .failed ? 86_400 : 4 * 3_600 }
    }

    public static let titleLimit = 200
    public static let bodyLimit = 300

    public var id: UUID
    public var kind: Kind
    public var title: String
    public var body: String
    public var taskID: String?
    /// The approval the alert asks about, so the phone can answer it and the Mac can take the alert back.
    public var approval: String?

    /// A push carries at most 4 KB, so the text is cut here and not by Apple's refusal.
    public init(id: UUID = UUID(), kind: Kind, title: String, body: String, taskID: String? = nil, approval: String? = nil) {
        (self.id, self.kind, self.taskID, self.approval) = (id, kind, taskID, approval)
        self.title = String(title.prefix(Self.titleLimit))
        self.body = String(body.prefix(Self.bodyLimit))
    }
}

/// The Mac's side of a push to a phone: the request for one phone and what Apple's answer means.
/// https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns
public enum APNs {
    /// Key IDs and Team IDs are 10 letters and digits.
    public static func isIdentifier(_ text: String) -> Bool { text.count == 10 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }

    public static func isKey(_ pem: String) -> Bool { (try? P256.Signing.PrivateKey(pemRepresentation: pem)) != nil }

    public static func host(sandbox: Bool) -> String { sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com" }

    /// Apple's token is hex of a length it does not promise, so only the characters are checked, and the length is capped to keep a record small.
    public static func isToken(_ text: String) -> Bool { (1...256).contains(text.count) && text.allSatisfy(\.isHexDigit) }

    private struct AlertPayload: Encodable {
        struct Aps: Encodable {
            struct Alert: Encodable { var title: String, body: String }
            var alert: Alert
            var sound = "default"
            var threadID: String?
            enum CodingKeys: String, CodingKey { case alert, sound, threadID = "thread-id" }
        }
        var aps: Aps
        var alertID: UUID
        var approvalID: String?
        var kind: AlertPush.Kind
        var taskID: String?
    }

    private struct RetractPayload: Encodable {
        struct Aps: Encodable {
            var contentAvailable = 1
            enum CodingKeys: String, CodingKey { case contentAvailable = "content-available" }
        }
        var aps = Aps()
        var retract: [UUID]
    }

    /// A visible alert for one phone, which Apple shows even when the app is closed. `alert.id` is the collapse id, so the phone can find the delivered notification again to take it back.
    /// Throws `URLError.badURL` when `deviceToken` is not hex, so a token can never change the path.
    public static func alertRequest(deviceToken: String, jwt: String, bundleID: String, alert: AlertPush, sandbox: Bool, now: Date) throws -> URLRequest {
        let body = try JSONEncoder().encode(AlertPayload(aps: .init(alert: .init(title: alert.title, body: alert.body), threadID: alert.taskID), alertID: alert.id, approvalID: alert.approval, kind: alert.kind, taskID: alert.taskID))
        var request = post(url: try endpoint(deviceToken: deviceToken, sandbox: sandbox), jwt: jwt, pushType: "alert", topic: bundleID, priority: 10, expiration: Int(now.timeIntervalSince1970) + Int(alert.kind.lifetime), body: body)
        request.setValue(alert.id.uuidString, forHTTPHeaderField: "apns-collapse-id")
        return request
    }

    /// A silent push that tells the phone to take the delivered alerts `ids` off its screen, because the person answered what they asked.
    public static func retractRequest(deviceToken: String, jwt: String, bundleID: String, ids: [UUID], sandbox: Bool, now: Date) throws -> URLRequest {
        post(url: try endpoint(deviceToken: deviceToken, sandbox: sandbox), jwt: jwt, pushType: "background", topic: bundleID, priority: 5, expiration: Int(now.timeIntervalSince1970) + 3600, body: try JSONEncoder().encode(RetractPayload(retract: ids)))
    }

    public enum LiveActivityEvent: String, Sendable { case start, update, end }

    /// A Live Activity push. `start` goes to the phone's push-to-start token, `update` and `end` to the running activity's own token. An update goes stale after an hour,
    /// so a Mac that stops sending is shown as stale and not as live. Approvals are sent at once; other changes can wait.
    public static func liveActivityRequest(deviceToken: String, jwt: String, bundleID: String, event: LiveActivityEvent, state: RunActivity, sandbox: Bool, now: Date) throws -> URLRequest {
        struct Aps: Encodable {
            var timestamp: Int, event: String, contentState: RunActivity, staleDate: Int?, dismissalDate: Int?
            var attributesType: String?, attributes: [String: String]?, alert: AlertPayload.Aps.Alert?
            enum CodingKeys: String, CodingKey {
                case timestamp, event, contentState = "content-state", staleDate = "stale-date", dismissalDate = "dismissal-date", attributesType = "attributes-type", attributes, alert
            }
        }
        let stamp = Int(now.timeIntervalSince1970)
        let starting = event == .start
        let aps = Aps(timestamp: stamp, event: event.rawValue, contentState: state, staleDate: event == .end ? nil : stamp + 3600, dismissalDate: event == .end ? stamp : nil,
                      attributesType: starting ? RunActivity.attributesType : nil, attributes: starting ? [:] : nil, alert: starting ? .init(title: "Rick", body: state.title) : nil)
        let body = try JSONEncoder().encode(["aps": aps])
        return post(url: try endpoint(deviceToken: deviceToken, sandbox: sandbox), jwt: jwt, pushType: "liveactivity", topic: bundleID + ".push-type.liveactivity", priority: state.ask == nil ? 5 : 10, expiration: stamp + 3600, body: body)
    }

    private static func endpoint(deviceToken: String, sandbox: Bool) throws -> URL {
        guard isToken(deviceToken), let url = URL(string: "https://\(host(sandbox: sandbox))/3/device/\(deviceToken)") else { throw URLError(.badURL) }
        return url
    }

    private static func post(url: URL, jwt: String, pushType: String, topic: String, priority: Int, expiration: Int, body: Data) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(pushType, forHTTPHeaderField: "apns-push-type")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue(String(priority), forHTTPHeaderField: "apns-priority")
        request.setValue(String(expiration), forHTTPHeaderField: "apns-expiration")
        return request
    }

    /// `status` is 0 when no HTTP response came back.
    public static func reply(status: Int, body: Data) -> APNsReply {
        struct Failure: Decodable { var reason: String? }
        let reason = (try? JSONDecoder().decode(Failure.self, from: body))?.reason
        switch (status, reason) {
        case (200, _): return .sent
        case (410, _): return .gone
        case (400, "BadDeviceToken"): return .badToken
        case (403, "InvalidProviderToken"): return .expired("Apple did not accept the key. Check that the Key ID and Team ID belong to this .p8, and that the key has APNs enabled.")
        case (403, "ExpiredProviderToken"): return .expired("Apple found the key's token out of date. Check this Mac's clock.")
        case (403, _): return .auth("Apple refused the key (\(reason ?? "status 403")).")
        case (429, "TooManyProviderTokenUpdates"): return .auth("Apple limits how often a key may sign in. Rick tries again in a few minutes.")
        case (429, _), (500..., _), (0, _): return .retry
        default: return .rejected(reason ?? "status \(status)")
        }
    }
}

/// The ES256 token that signs requests for Apple. Apple wants one reused for 20 to 60 minutes and refuses a new one sooner than 20 minutes, so it is signed again after 40.
public struct ProviderToken: Sendable {
    public static let lifetime: TimeInterval = 2400
    public static let minimumAge: TimeInterval = 1200

    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private var cached: (jwt: String, issued: Date)?

    /// Nil when the `.p8` text is not a P-256 key or either ID is malformed.
    public init?(pem: String, keyID: String, teamID: String) {
        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pem), APNs.isIdentifier(keyID), APNs.isIdentifier(teamID) else { return nil }
        (self.key, self.keyID, self.teamID) = (key, keyID, teamID)
    }

    public mutating func jwt(at now: Date) throws -> String {
        if let cached, (0..<Self.lifetime).contains(now.timeIntervalSince(cached.issued)) { return cached.jwt }
        let signing = "\(Self.base64URL(Data(#"{"alg":"ES256","kid":"\#(keyID)"}"#.utf8))).\(Self.base64URL(Data(#"{"iss":"\#(teamID)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8)))"
        let jwt = "\(signing).\(Self.base64URL(try key.signature(for: Data(signing.utf8)).rawRepresentation))"
        cached = (jwt, now)
        return jwt
    }

    /// Forgets the signed token so the next request signs a new one, but only when Apple would take a replacement. Returns whether it did.
    public mutating func refresh(at now: Date) -> Bool {
        guard let cached, now.timeIntervalSince(cached.issued) >= Self.minimumAge else { return false }
        self.cached = nil
        return true
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
