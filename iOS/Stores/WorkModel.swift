import Foundation
import Observation
import RCore
import RPhone

/// What the Mac is doing for the phone and what waits on the person: Mac tasks, approvals (the Mac's and the phone's own) and the Mac's presence.
@MainActor @Observable
final class WorkModel {
    private(set) var snapshot = MacWorkSnapshot()
    private(set) var mac: MacPresenceView?
    /// What each Mac shares of its MCP servers, skills and app settings, by Mac id.
    private(set) var connections: [String: ConnectionsSnapshot] = [:]
    /// A Mac task that has not finished or a Mac request still waiting for an answer, which is when the direct link earns its radio time. The phone's own approvals do not count.
    private(set) var hasLiveMacWork = false
    /// Why the last decision or cancel did not go through, in words the person can read. Cleared by the next one.
    private(set) var failure: String?

    @ObservationIgnored private var client: (any MacWorking)?
    @ObservationIgnored private var queue: PhoneApprovalQueue?
    @ObservationIgnored private var base = MacWorkSnapshot()
    @ObservationIgnored private var phone: [ApprovalView] = []
    @ObservationIgnored private var consumers: [Task<Void, Never>] = []
    @ObservationIgnored private var interestChain: Task<Void, Never>?
    @ObservationIgnored private var interested: Set<UUID> = []
    @ObservationIgnored private var interest = false
    @ObservationIgnored private var suspended = false
    /// Called with each merged snapshot that differs from the last, so the models derived from it rebuild once.
    @ObservationIgnored var onChange: (@MainActor (MacWorkSnapshot) -> Void)?

    func attach(client: any MacWorking, queue: PhoneApprovalQueue) {
        self.client = client
        self.queue = queue
    }

    /// Starts observing. The phone's own approvals arrive at once; the Mac's snapshot follows from one database observation that stays quiet while nothing changes.
    func start() {
        guard let client, let queue, consumers.isEmpty, !suspended else { return }
        consumers = [
            Task { for await snapshot in client.snapshots() { self.base = snapshot; self.publish() } },
            Task { for await pending in Observations({ queue.pending }) { self.phone = pending; self.publish() } },
            Task { for await shared in client.connections() { self.connections = shared } },
        ]
    }

    func suspend() {
        suspended = true
        consumers.forEach { $0.cancel() }
        consumers = []
        applyInterest()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        start()
        applyInterest()
    }

    private func publish() {
        let merged = MacWorkSnapshot(tasks: base.tasks, approvals: phone + base.approvals, macs: base.macs)
        guard merged != snapshot else { return }
        snapshot = merged
        let latest = merged.macs.max { $0.lastSeen < $1.lastSeen }
        if latest != mac { mac = latest }
        let live = base.tasks.contains { !$0.state.isTerminal } || base.approvals.contains { $0.state == .pending }
        if live != hasLiveMacWork { hasLiveMacWork = live }
        onChange?(merged)
    }

    func steps(of task: TaskID) async -> [MacStepView] {
        await client?.steps(of: task, limit: WorkLimits.maxStepsPerTask) ?? []
    }

    func decide(_ approval: String, _ decision: ApprovalDecision, holdMs: Int) async {
        failure = nil
        if phone.contains(where: { $0.id == approval }) { queue?.answer(approval, decision, holdMs: holdMs); return }
        await attempt { try await $0.decide(approval, decision, holdMs: holdMs) }
    }

    func cancel(_ task: TaskID) async {
        failure = nil
        await attempt { try await $0.cancel(task) }
    }

    /// `awakeUntil` asks the Mac to stay awake until then; a time already past ends that request.
    func setPreference(stayReachable: Bool?, lidAwake: Bool?, awakeUntil: Date? = nil) async {
        guard let id = mac?.id else { return }
        failure = nil
        await attempt { try await $0.setPreference(mac: id, stayReachable: stayReachable, lidAwake: lidAwake, awakeUntil: awakeUntil) }
    }

    /// Asks the Mac to turn one MCP server or skill on or off. It reaches the Mac when it syncs, and the Mac's next snapshot shows the result.
    func setConnection(_ kind: ConnectionKind, id: String, enabled: Bool) async {
        guard let mac = mac?.id else { return }
        failure = nil
        await attempt { try await $0.setConnection(mac: mac, kind: kind, id: id, enabled: enabled) }
    }

    private func attempt(_ work: (any MacWorking) async throws -> Void) async {
        guard let client else { return }
        do { try await work(client) } catch { failure = error.localizedDescription }
    }

    /// A screen shows something that moves. Each screen reports under its own `owner`, so the order screens appear and disappear in cannot switch another's interest off.
    /// Polling runs while any owner is interested, the scene is active and a Mac task or approval is live; changes are applied in order.
    func setLiveInterest(_ on: Bool, owner: UUID) {
        if on { interested.insert(owner) } else { interested.remove(owner) }
        applyInterest()
    }

    private func applyInterest() {
        let wanted = !interested.isEmpty && !suspended
        guard wanted != interest, let client else { return }
        interest = wanted
        let previous = interestChain
        interestChain = Task {
            await previous?.value
            await client.setLiveInterest(wanted)
        }
    }
}
