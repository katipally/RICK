import Foundation
import RCore
import RLink

/// Alerts a phone whose app is closed, straight from this Mac to Apple with the owner's own APNs key. No Rick server is involved.
/// Without the key it does nothing and says so in `status`; it never pretends to have sent.
actor LinkPusher {
    typealias Transport = @Sendable (URLRequest) async -> (status: Int, body: Data)

    private let store: LinkStore
    private let secrets: any LinkSecrets
    private let send: Transport
    private var token: ProviderToken?
    private var loaded: APNsSettings?
    /// The alert shown for each approval, so answering anywhere can take it back.
    private var shown: [String: UUID] = [:]
    private var tracker = RunActivityTracker()
    private(set) var problem: String?

    static let live: Transport = { request in
        let session = URLSession(configuration: .ephemeral)
        guard let (body, response) = try? await session.data(for: request) else { return (0, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body)
    }

    init(store: LinkStore, secrets: any LinkSecrets, send: @escaping Transport = LinkPusher.live) { self.store = store; self.secrets = secrets; self.send = send }

    /// What `rick doctor` shows.
    var status: (ok: Bool, text: String) {
        guard secrets.apns != nil else { return (false, "no APNs key: a phone with Rick closed gets no alerts. Add one with: rick pair apns --key FILE.p8 --key-id ID --team-id TEAM --bundle-id ID") }
        if let problem { return (false, problem) }
        return (true, "alerts go to \(store.devices.filter { $0.push?.alertToken != nil }.count) phone(s)")
    }

    func reload() { loaded = nil; token = nil; problem = nil }

    /// Turns what the engine reports into alerts: an approval asked, an approval answered somewhere else, a phone's own task ending.
    func handle(_ envelope: EventEnvelope, taskOrigin: @Sendable (TaskID) async -> String?) async {
        await updateActivity(envelope)
        switch envelope.event {
        case .approvalRequested(let id, let tool, _, let summary, _, _):
            let alert = AlertPush(kind: .approval, title: "Rick needs your OK: \(tool)", body: summary, taskID: envelope.taskID, approval: id)
            shown[id] = alert.id
            await deliver { try APNs.alertRequest(deviceToken: $0.token, jwt: $0.jwt, bundleID: $0.bundle, alert: alert, sandbox: $0.sandbox, now: .now) }
        case .approvalResolved(let id, _, _):
            guard let alert = shown.removeValue(forKey: id) else { return }
            await deliver { try APNs.retractRequest(deviceToken: $0.token, jwt: $0.jwt, bundleID: $0.bundle, ids: [alert], sandbox: $0.sandbox, now: .now) }
        case .taskStatus(let status, _) where status == .completed || status == .failed:
            guard await taskOrigin(envelope.taskID)?.hasPrefix("phone:") == true else { return }
            let alert = AlertPush(kind: status == .completed ? .finished : .failed, title: status == .completed ? "Rick finished" : "Rick could not finish", body: "Open Rick to see the result.", taskID: envelope.taskID)
            await deliver { try APNs.alertRequest(deviceToken: $0.token, jwt: $0.jwt, bundleID: $0.bundle, alert: alert, sandbox: $0.sandbox, now: .now) }
        default: break
        }
    }

    /// Keeps each phone's Live Activity in step with the tasks and approvals. A phone with a running activity gets an update or its end; one with none but a push-to-start token gets a new one.
    private func updateActivity(_ envelope: EventEnvelope) async {
        let before = tracker.state
        tracker.apply(envelope)
        guard tracker.state != before else { return }
        let state = tracker.state ?? before
        guard let state else { return }
        let event: APNs.LiveActivityEvent = tracker.state == nil ? .end : .update
        await deliver({ push in
            if let live = push.liveActivityToken { return (.liveActivity, live) }
            return event == .end ? nil : push.startToken.map { (.start, $0) }
        }) { try APNs.liveActivityRequest(deviceToken: $0.token, jwt: $0.jwt, bundleID: $0.bundle, event: $0.kind == .start ? .start : event, state: state, sandbox: $0.sandbox, now: .now) }
    }

    private struct Target { let kind: PushRegistration.Token, token: String, jwt: String, bundle: String, sandbox: Bool }

    private static let alertToken: @Sendable (PushRegistration) -> (PushRegistration.Token, String)? = { push in push.alertToken.map { (.alert, $0) } }

    /// One request per phone that has a token `pick` chooses. A token Apple calls gone is dropped; a stale provider token is signed again once.
    /// A phone with notifications off gets no alert, but Live Activities are not notifications and still go.
    private func deliver(_ pick: @Sendable (PushRegistration) -> (PushRegistration.Token, String)? = alertToken, _ build: (Target) throws -> URLRequest) async {
        guard let settings = secrets.apns else { return }
        if loaded != settings { loaded = settings; token = ProviderToken(pem: settings.pem, keyID: settings.keyID, teamID: settings.teamID); problem = token == nil ? "the stored APNs key is not usable: add it again" : nil }
        for device in store.devices {
            guard let push = device.push, let (kind, deviceToken) = pick(push), push.allowed != false || kind != .alert else { continue }
            var retried = false
            while true {
                guard let jwt = try? token?.jwt(at: .now), let request = try? build(Target(kind: kind, token: deviceToken, jwt: jwt, bundle: settings.bundleID, sandbox: push.sandbox)) else { break }
                let (status, body) = await send(request)
                switch APNs.reply(status: status, body: body) {
                case .sent: problem = nil
                case .gone: store.update { $0.clearPush(kind, of: device.id, ifToken: deviceToken) }
                case .badToken, .rejected: break
                case .retry: problem = "Apple is busy or unreachable; alerts may be late."
                case .auth(let text): problem = text
                case .expired(let text):
                    if !retried, token?.refresh(at: .now) == true { retried = true; continue }
                    problem = text
                }
                break
            }
        }
    }
}
