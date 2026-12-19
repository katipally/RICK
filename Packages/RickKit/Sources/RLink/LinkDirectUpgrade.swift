import Foundation
import Network
import Observation
import os

/// Opens the internet direct path (`Direct`) in the background while the phone has no link, and when it opens `LinkClient` moves onto it. Each attempt first dials the Mac's tailnet address
/// when it has published one, which needs no punch; the rest is for a phone and Mac that are not on one tailnet. iCloud only carries the offer and the answer
/// (`LinkRendezvous`) that let the two sides find each other. One attempt runs at a time: a network change tries at once, the app coming forward within `reopen` seconds, and a failed
/// attempt waits `delays` before the next while the app stays in front. Every attempt goes out over IPv6 and IPv4 together, through the Mac's router mapping when it has one. A symmetric NAT
/// on either end gets the birthday paths (`Birthday`) once per network change or retry, and only if all of that failed is the network reported as strict: it is then not tried again
/// until the network changes.
@MainActor @Observable
public final class LinkDirectUpgrade {
    /// Why the last attempt did not open a link, for a screen that explains it.
    public enum Reason: Equatable, Sendable { case network, macUnreachable, noAnswer, noMac, iCloud, failed }
    public enum State: Equatable, Sendable { case idle, trying, connected, blocked(Reason) }
    private static let log = Logger(subsystem: "com.katipally.rick", category: "link-direct")
    private enum Outcome { case connected, failed(Reason), blocked(Reason) }

    /// Waits after a failed attempt, the last one repeating. A Mac that sleeps or a network that drops UDP is not worth a write to iCloud every few seconds.
    static let delays: [TimeInterval] = [30, 120, 600]
    /// Consecutive attempts the Mac never answered before the phone stops trying until the network, the Mac's presence or the person says otherwise: a Mac that sleeps does not wake for a fifth offer.
    static let giveUpAfter = 4
    /// After a link opens, the earliest the next attempt may start if it drops, so a path that flaps does not loop. Also the longest the app coming forward waits on an earlier failure,
    /// since a long backoff was spent mostly with the app away.
    static let reopen: TimeInterval = 30
    /// Lets a new network settle before the first STUN query.
    static let settling: TimeInterval = 2
    /// How long a scheduled attempt waits for the Mac's answer: the Mac needs a push or a poll to see the offer, then a few seconds to find its own address.
    static let answerWait = Duration.seconds(45)
    /// Seconds the tailnet dial gets: past any tunnel's round trip, short enough that a phone without Tailscale moves on to the punch.
    static let tailnetDial = 3

    public private(set) var state = State.idle
    /// The app is in front and has no link, so an attempt is possible.
    public private(set) var wanted = false

    @ObservationIgnored private let adopt: @MainActor (NWConnection, String, LinkKind) async -> Bool
    @ObservationIgnored private let tailnet: @Sendable (String) async -> HostPort?
    @ObservationIgnored private let mac: @MainActor () -> String?
    @ObservationIgnored private let rendezvous: @Sendable (PunchInfo, String, Duration) async throws -> PunchInfo?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var notBefore = Date.distantPast
    @ObservationIgnored private var blocked = false
    /// The birthday paths are still owed for this network: they cost sockets and packets, so a fresh network or a retry earns one and low power mode does not. Spent when one runs.
    @ObservationIgnored private var trial = true

    /// `rendezvous` leaves the Mac `mac` an offer in iCloud and returns its answer, nil when none comes within the wait; it throws when the offer cannot be saved.
    /// `tailnet` returns where the Mac `mac` published its tailnet address, nil when it has not.
    init(adopt: @escaping @MainActor (NWConnection, String, LinkKind) async -> Bool, mac: @escaping @MainActor () -> String?, tailnet: @escaping @Sendable (String) async -> HostPort?,
         rendezvous: @escaping @Sendable (PunchInfo, String, Duration) async throws -> PunchInfo?) {
        (self.adopt, self.mac, self.tailnet, self.rendezvous) = (adopt, mac, tailnet, rendezvous)
    }

    /// Nothing better is up: attempts are allowed.
    func start() {
        guard !wanted else { return }
        wanted = true
        if state == .connected { state = .idle }
        if !blocked { schedule(after: min(Self.reopen, max(0, notBefore.timeIntervalSinceNow))) }
    }

    /// A Nearby link came up or the app left the front. What failed so far is kept for the next `start`.
    func stop() {
        wanted = false
        task?.cancel()
        if state == .trying { state = .idle }
    }

    /// The person asked: forget what failed and try now, unless an attempt is already running.
    public func retryNow() {
        guard wanted, state != .trying else { return }
        (failures, notBefore, blocked, trial) = (0, .distantPast, false, true)
        task?.cancel()
        schedule(after: 0)
    }

    func routeChanged() {
        (failures, notBefore, blocked, trial) = (0, .distantPast, false, !ProcessInfo.processInfo.isLowPowerModeEnabled)
        if state != .connected { state = .idle }
        guard wanted else { return }
        task?.cancel()
        schedule(after: Self.settling)
    }

    /// The new task waits for the one it replaces to finish, which is what keeps two attempts from overlapping.
    private func schedule(after delay: TimeInterval) {
        let previous = task
        task = Task {
            await previous?.value
            try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(max(1, delay / 10)))
            guard !Task.isCancelled, wanted else { return }
            state = .trying
            let outcome = await attempt()
            // Moving onto the new link stops this task, so a success is recorded before the cancellation check.
            if case .connected = outcome {
                state = .connected
                failures = 0
                notBefore = Date().addingTimeInterval(Self.reopen)
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .connected: break
            case .blocked(let reason):
                state = .blocked(reason)
                blocked = true
            case .failed(let reason):
                state = .blocked(reason)
                let wait = Self.delays[min(failures, Self.delays.count - 1)]
                failures += 1
                if reason == .noAnswer, failures >= Self.giveUpAfter {
                    blocked = true
                    return
                }
                notBefore = Date().addingTimeInterval(wait)
                schedule(after: wait)
            }
        }
    }

    /// Finds where this phone can be reached, offers that to the Mac through iCloud, punches toward the Mac's answer and opens the stream. Bounded by `answerWait`, `Punch.phoneWindow`,
    /// `Direct.connectWindow` and the Mac's handshake on the stream.
    private func attempt() async -> Outcome {
        let outcome = await run()
        Self.log.info("attempt ended: \(String(describing: outcome), privacy: .public)")
        return outcome
    }

    private func run() async -> Outcome {
        guard let mac = mac() else { return .failed(.noMac) }
        if await viaTailnet(mac) { return .connected }
        guard let sockets = try? PunchSockets() else { return .failed(.failed) }
        defer { sockets.close() }
        let found = await sockets.gather()
        Self.log.info("gathered \(found.candidates.count) candidates, nat \(String(describing: found.nat), privacy: .public)")
        guard found.canPunch || (found.nat == .symmetric && trial) else { return found.nat == .symmetric ? .blocked(.network) : .failed(.network) }
        let offer = PunchInfo(found, birthday: trial ? true : nil)
        let keepAlive = Task { await sockets.keepAlive() }
        let answer: PunchInfo?
        do { answer = try await rendezvous(offer, mac, Self.answerWait) } catch {
            keepAlive.cancel()
            await keepAlive.value
            // The wait for the answer is a sleep, so a cancelled attempt (a network change, a link that opened) lands here too; it is not an iCloud failure.
            if error is CancellationError || Task.isCancelled { return .failed(.noAnswer) }
            Self.log.error("offer not saved: \(error.localizedDescription, privacy: .public)")
            return .failed(.iCloud)
        }
        keepAlive.cancel()
        await keepAlive.value
        guard let answer, answer.nonce == offer.nonce, answer.isValid, !Task.isCancelled else { return .failed(.noAnswer) }
        let plan = Birthday.plan(ours: offer, peer: answer)
        guard plan != nil || answer.nat != .symmetric || answer.usable.contains(where: { $0.address.isIPv6 }) else { return .blocked(.macUnreachable) }
        guard plan != nil || offer.reaches(answer) else { return .blocked(.network) }
        if plan != nil { trial = false }
        Self.log.info("punching, birthday \(plan != nil, privacy: .public)")
        guard let path = await sockets.punch(answer, as: .phone, window: Punch.phoneWindow, birthday: plan) else {
            return plan == nil ? .failed(.failed) : .blocked(answer.nat == .symmetric ? .macUnreachable : .network)
        }
        guard let stream = try? await Direct.connect(path, nonce: offer.nonce) else { return .failed(.failed) }
        guard !Task.isCancelled else {
            stream.cancel()
            return .failed(.failed)
        }
        return await adopt(stream, mac, .direct) ? .connected : .failed(.failed)
    }

    private func viaTailnet(_ mac: String) async -> Bool {
        guard let found = await tailnet(mac), let port = NWEndpoint.Port(rawValue: found.port) else { return false }
        let link = Link(to: .hostPort(host: NWEndpoint.Host(found.host), port: port), timeout: Self.tailnetDial)
        guard (try? await link.open()) != nil, !Task.isCancelled else {
            link.close()
            return false
        }
        return await adopt(link.connection, mac, .tailnet)
    }
}
