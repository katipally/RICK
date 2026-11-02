import Foundation
import Observation
import RCore
import RLink

enum PairingFailure: LocalizedError {
    case notACode, expired, noKey
    var errorDescription: String? {
        switch self {
        case .notACode: "That is not a Rick pairing code. Scan the code from rick pair on your Mac, or paste its link."
        case .expired: "That code has expired. Run rick pair on your Mac for a new one."
        case .noKey: "The Keychain would not keep this phone's key, so it cannot pair."
        }
    }
}

@MainActor @Observable
final class PhoneModel {
    enum Link: Hashable {
        case unpaired, connecting, online(ConnectionMode), offline(String), revoked
        var isOnline: Bool { if case .online = self { true } else { false } }
    }

    private(set) var link: Link
    private(set) var mac: PairedMac?
    private(set) var feed = Feed()
    private(set) var stayAwake: Date?
    /// Messages written while the Mac was unreachable, sent in order once it is back.
    private(set) var outbox: Outbox
    /// The newest still of the Mac's screen while watching. Off whenever the link drops or the person stops.
    private(set) var screenFrame: Data?
    private(set) var screen = ScreenState.off
    /// What the Lock Screen shows: the tasks Rick is running and the approval that runs out first. Nil when there is nothing to show.
    var activity: RunActivity? { RunActivity(goals: feed.turns.filter { $0.isLive }.map(\.goal), asks: feed.pendingApprovals) }
    /// A short message for the person, shown once: a stale answer, a refused command.
    var notice: String?

    private let vault: Vault
    private let dialer: any MacDialer
    private var loop: Task<Void, Never>?
    private var client: (any MacLink)?
    private var push: PushRegistration?

    /// The one instance the app uses, so a Lock Screen button that launches the app in the background answers through the same model.
    static let shared = PhoneModel(vault: Vault(store: KeychainStore()))

    init(vault: Vault, dialer: any MacDialer = LiveDialer()) {
        self.vault = vault; self.dialer = dialer
        let saved = vault.mac()
        outbox = vault.outbox()
        mac = saved
        link = saved == nil ? .unpaired : .offline("Not connected yet.")
    }

    // MARK: Connection

    /// Connects and keeps connected until `stop`. Safe to call again.
    func start() {
        guard mac != nil, loop == nil, link != .revoked else { return }
        loop = Task { await run() }
    }

    /// Drops the link, as when the app leaves the screen: a backgrounded phone cannot hold a socket anyway.
    func stop() {
        endWatching()
        loop?.cancel(); loop = nil
        client?.close(); client = nil
    }

    private func run() async {
        var backoff = Backoff()
        while !Task.isCancelled, let mac, let identity = vault.identity() {
            link = .connecting
            do {
                let dialed = try await dialer.dial(mac, identity: identity, secret: nil)
                backoff.reset()
                client = dialed.link
                followScreen(dialed.link)
                remember(dialed.endpoint)
                link = .online(ConnectionMode.select(direct: dialed.endpoint.kind))
                try await serve(dialed.link)
            } catch LinkClientError.rejected(.unknownDevice) {
                link = .revoked
                return
            } catch {
                if Task.isCancelled { return }
                link = .offline(Self.describe(error))
            }
            endWatching()
            client?.close(); client = nil
            try? await Task.sleep(for: .seconds(backoff.next()))
        }
    }

    /// One connected session: load, catch up, then follow until the link breaks. Always ends by throwing.
    private func serve(_ link: any MacLink) async throws {
        guard case .tasks(let records) = try await link.request(.tasks(limit: 40)) else { throw LinkClientError.disconnected }
        feed.merge(records)
        if case .approvals(let cards) = try await link.request(.approvals) { feed.setApprovals(cards) }
        if case .stayAwake(let since) = try await link.request(.stayAwakeStatus) { stayAwake = since }
        try await sendPush(over: link)
        await flushOutbox()
        let since = feed.cursor
        for record in records where feed.turn(record.id).map({ $0.isLive && !$0.hasEvents }) == true { try await replay(record, over: link) }
        let stream = try await link.subscribe(task: nil, since: since)
        for try await envelope in stream.events { feed.apply(envelope) }
        throw LinkClientError.disconnected
    }

    /// Rebuilds a running task's reply from its first event, up to where the live stream picks up.
    private func replay(_ record: TaskRecord, over link: any MacLink) async throws {
        guard record.lastSeq > 0 else { return }
        let stream = try await link.subscribe(task: record.id, since: 0)
        feed.restart(record.id)
        if stream.truncated { feed.fallBack(to: record) }
        for try await envelope in stream.events {
            feed.apply(envelope)
            if envelope.seq >= record.lastSeq { return }
        }
    }

    private func remember(_ endpoint: Endpoint) {
        guard endpoint.kind != .direct, var saved = mac, saved.endpoints.first != endpoint else { return }
        saved.endpoints = [endpoint] + saved.endpoints.filter { $0 != endpoint }
        mac = saved
        vault.save(saved)
    }

    static func describe(_ error: Error) -> String {
        switch error as? LinkClientError {
        case .unreachable?, .timedOut?: "Your Mac did not answer. It may be asleep, off, or on another network."
        case .disconnected?: "The connection to your Mac dropped."
        case .overrun?: "Rick fell behind and is catching up."
        case .rejected(.unsupportedVersion)?: "This phone and your Mac need the same version of Rick."
        case .rejected?: "Your Mac does not recognize this phone."
        case .remote(_, let message)?: message
        case nil: error.localizedDescription
        }
    }

    // MARK: Pairing

    func pair(with text: String) async throws {
        guard let payload = try? PairingPayload(text: text) else { throw PairingFailure.notACode }
        guard payload.expires > .now else { throw PairingFailure.expired }
        guard let identity = vault.identity() else { throw PairingFailure.noKey }
        var fresh = PairedMac(macID: payload.macID, name: "Mac", publicKey: payload.macPublicKey, endpoints: payload.endpoints, deviceID: UUID())
        let dialed = try await dialer.dial(fresh, identity: identity, secret: payload.secret)
        fresh.name = dialed.link.macName
        dialed.link.close()
        guard vault.save(fresh) else { throw PairingFailure.noKey }
        stop()
        feed = Feed(); stayAwake = nil
        mac = fresh
        link = .connecting
        start()
    }

    /// Leaves this Mac. The Mac keeps listing the phone until `rick pair revoke` there.
    func forget() {
        stop()
        vault.forget()
        mac = nil; feed = Feed(); stayAwake = nil; outbox = Outbox()
        link = .unpaired
    }

    // MARK: Commands

    private func call(_ command: LinkCommand) async throws -> LinkReply {
        guard let client else { throw LinkClientError.disconnected }
        return try await client.request(command)
    }

    private enum Delivery { case sent, offline, refused(String) }

    /// One attempt at starting a task. The message's id is the key the Mac dedupes on, so trying again after a lost answer cannot start it twice.
    private func deliver(_ message: Outbox.Message) async -> Delivery {
        do {
            guard case .task(let record) = try await call(.run(goal: message.goal, key: message.id.uuidString)) else { return .refused("The Mac sent an unexpected reply.") }
            feed.merge([record])
            return .sent
        } catch LinkClientError.remote(_, let why) {
            return .refused(why)
        } catch {
            return .offline
        }
    }

    /// True when the message was sent or is waiting in the outbox; false when it was refused or the outbox is full, with the reason in `notice`.
    @discardableResult
    func send(_ goal: String) async -> Bool {
        let message = Outbox.Message(goal: goal)
        switch await deliver(message) {
        case .sent: return true
        case .refused(let why): notice = "Not sent. " + why; return false
        case .offline:
            guard outbox.add(message) else { notice = "Too many messages are waiting for your Mac. Wait for it to come back."; return false }
            vault.save(outbox)
            return true
        }
    }

    /// Sends what waited, oldest first, and stops at the first one the link drops on so order is kept. One the Mac refuses is dropped with a note, so it cannot block the rest.
    private func flushOutbox() async {
        for message in outbox.messages {
            switch await deliver(message) {
            case .sent: break
            case .offline: return
            case .refused(let why): notice = "Rick could not take \"\(message.goal.prefix(40))\". " + why
            }
            outbox.remove(message.id)
            vault.save(outbox)
        }
    }

    func cancelWaiting(_ id: UUID) {
        outbox.remove(id)
        vault.save(outbox)
    }

    func stop(_ task: TaskID) async {
        do { _ = try await call(.stop(task: task)) } catch { notice = "Could not stop it. " + Self.describe(error) }
    }

    func steer(_ task: TaskID, _ text: String) async {
        do { _ = try await call(.steer(task: task, text: text)) } catch { notice = "Not sent to the task. " + Self.describe(error) }
    }

    /// Only a one-time answer is offered: remembering "always" is a decision for the Mac.
    func answer(_ card: ApprovalCard, allow: Bool) async { await respond(to: card.id, allow: allow) }

    private func respond(to id: String, allow: Bool) async {
        do {
            guard case .answered(let accepted) = try await call(.approve(id: id, decision: allow ? .allowOnce : .deny)) else { return }
            feed.resolve(id)
            if !accepted { notice = "Another device answered first." }
        } catch {
            notice = "Your answer did not reach the Mac. " + Self.describe(error)
        }
    }

    /// A Lock Screen button. With no open link it connects first and gives up after 25 s. The Mac keeps the request until it expires, then denies it.
    func answer(approval id: String, allow: Bool) async {
        let wasRunning = loop != nil
        start()
        defer { if !wasRunning { stop() } }
        guard await connected(within: .seconds(25)) else { notice = "Your answer did not reach the Mac. " + Self.describe(LinkClientError.timedOut); return }
        await respond(to: id, allow: allow)
    }

    private func connected(within limit: Duration) async -> Bool {
        let end = ContinuousClock.now + limit
        while client == nil, ContinuousClock.now < end, link != .revoked { try? await Task.sleep(for: .milliseconds(100)) }
        return client != nil
    }

    func press(_ card: WidgetCard, action: String, values: [String: String]) async {
        guard let message = card.press(action, values: values) else { return }
        await send(message)
    }

    /// The Mac's rows for an `@` query. Empty when the Mac cannot be reached: the list just stays closed.
    func mentions(_ query: String) async -> [LinkMention] {
        guard case .mentions(let rows)? = try? await call(.mentions(query: query)) else { return [] }
        return rows
    }

    /// Screen sharing is off until this asks, and the Mac says whether it may.
    func watchScreen(_ on: Bool) async {
        guard client != nil else { screen = .unavailable; return }
        guard on else { endWatching(); _ = try? await call(.screen(false)); return }
        do {
            guard case .screen(let state) = try await call(.screen(true)) else { return }
            screen = state
        } catch { screen = .unavailable; notice = Self.describe(error) }
    }

    /// Readers for one connection, never cancelled: cancelling one ends its stream for good, and the person may watch again on the same connection. They end when it closes.
    private func followScreen(_ link: any MacLink) {
        Task { for await frame in link.frames where screen == .on { screenFrame = frame.jpeg } }
        Task { for await why in link.ends where screen == .on { screen = why; screenFrame = nil } }
    }

    private func endWatching() {
        screen = .off; screenFrame = nil
    }

    func setStayAwake(_ on: Bool) async {
        do { if case .stayAwake(let since) = try await call(.setStayAwake(on)) { stayAwake = since } } catch { notice = Self.describe(error) }
    }

    // MARK: Alerts

    /// Merges what iOS reported. A token or flag left nil keeps what was known, since each arrives from a different callback.
    func registerPush(token: String? = nil, allowed: Bool? = nil, liveActivity: String? = nil, start: String? = nil) {
        var next = push ?? PushRegistration(sandbox: Self.sandbox)
        next.alertToken = token ?? next.alertToken; next.allowed = allowed ?? next.allowed
        next.liveActivityToken = liveActivity ?? next.liveActivityToken; next.startToken = start ?? next.startToken
        push = next
        guard let client else { return }
        Task { try? await sendPush(over: client) }
    }

    private static var sandbox: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    private func sendPush(over link: any MacLink) async throws {
        guard var report = push else { return }
        report.updatedAt = .now
        _ = try await link.request(.registerPush(report))
    }
}
