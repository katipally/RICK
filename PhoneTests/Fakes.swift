import Foundation
import RCore
import RLink
@testable import Rick

final class MemoryStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    func read(_ account: String) -> Data? { lock.withLock { items[account] } }
    func write(_ data: Data, account: String) -> Bool { lock.withLock { items[account] = data }; return true }
    func remove(_ account: String) { lock.withLock { items[account] = nil } }
}

/// A Mac end that answers from a script. Streams the test hands out are the ones `subscribe` returns, in order.
final class FakeLink: MacLink, @unchecked Sendable {
    let macName = "Studio"
    let frames: AsyncStream<ScreenFrame>
    let ends: AsyncStream<ScreenState>
    private let feed: AsyncStream<ScreenFrame>.Continuation, endFeed: AsyncStream<ScreenState>.Continuation
    init() { (frames, feed) = AsyncStream.makeStream(); (ends, endFeed) = AsyncStream.makeStream() }
    func show(_ frame: ScreenFrame) { feed.yield(frame) }
    func end(_ why: ScreenState) { endFeed.yield(why) }
    var screenState = ScreenState.on
    private let lock = NSLock()
    private var streams: [AsyncThrowingStream<EventEnvelope, Error>.Continuation] = []
    private var subscriptions: [(task: TaskID?, since: UInt64)] = []
    private var commands: [LinkCommand] = []
    var tasks: [TaskRecord] = []
    var approvals: [ApprovalCard] = []
    var answered = true
    /// The next sends fail the way a dropped link does, after the Mac may already have started the task.
    var runFailures = 0
    var refusal: String?

    func request(_ command: LinkCommand) async throws -> LinkReply {
        lock.withLock { commands.append(command) }
        switch command {
        case .tasks: return .tasks(tasks)
        case .approvals: return .approvals(approvals)
        case .stayAwakeStatus, .setStayAwake: return .stayAwake(since: nil)
        case .approve: return .answered(accepted: answered)
        case .mentions: return .mentions([])
        case .screen(let on): return .screen(on ? screenState : .off)
        case .run(let goal, _):
            if let refusal { throw LinkClientError.remote(.usage, refusal) }
            if lock.withLock({ defer { runFailures = max(0, runFailures - 1) }; return runFailures > 0 }) { throw LinkClientError.disconnected }
            return .task(TaskRecord(id: "t_" + goal, origin: "phone", goal: goal))
        default: return .none
        }
    }

    func subscribe(task: TaskID?, since: UInt64) async throws -> LinkStream {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: EventEnvelope.self)
        lock.withLock { subscriptions.append((task, since)); streams.append(continuation) }
        return LinkStream(truncated: false, events: stream)
    }

    func close() { lock.withLock { streams }.forEach { $0.finish(throwing: LinkClientError.disconnected) } }

    func emit(_ envelope: EventEnvelope, on index: Int = 0) { _ = lock.withLock { streams[index] }.yield(envelope) }
    func drop(_ index: Int = 0) { lock.withLock { streams[index] }.finish(throwing: LinkClientError.disconnected) }
    var sent: [LinkCommand] { lock.withLock { commands } }
    var subscribed: [(task: TaskID?, since: UInt64)] { lock.withLock { subscriptions } }
}

final class FakeDialer: MacDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Result<FakeLink, Error>]
    private var count = 0
    private var used: [Data?] = []
    private let kind: Endpoint.Kind

    init(_ script: [Result<FakeLink, Error>], kind: Endpoint.Kind = .lan) { self.script = script; self.kind = kind }
    var dials: Int { lock.withLock { count } }
    var secrets: [Data?] { lock.withLock { used } }

    func dial(_ mac: PairedMac, identity: Identity, secret: Data?) async throws -> Dialed {
        let next = lock.withLock { () -> Result<FakeLink, Error> in
            count += 1; used.append(secret)
            return script.count > 1 ? script.removeFirst() : script[0]
        }
        return Dialed(link: try next.get(), endpoint: Endpoint(host: "10.0.0.2", port: 6768, kind: kind))
    }
}

func envelope(_ seq: UInt64, _ task: TaskID, _ event: RickEvent) -> EventEnvelope {
    EventEnvelope(seq: seq, taskID: task, turnID: nil, at: Date(timeIntervalSince1970: Double(seq)), event: event)
}

func envelope(_ seq: UInt64, _ event: RickEvent) -> EventEnvelope { envelope(seq, "t_1", event) }

@MainActor
func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@MainActor
func pairedModel(_ dialer: FakeDialer) -> PhoneModel {
    let vault = Vault(store: MemoryStore())
    vault.save(PairedMac(macID: UUID(), name: "Studio", publicKey: Identity().publicKey, endpoints: [Endpoint(host: "10.0.0.2", port: 6768, kind: .lan)], deviceID: UUID()))
    return PhoneModel(vault: vault, dialer: dialer)
}
