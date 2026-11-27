import Foundation
import GRDB
import RChat
import RCore
import RHome
import RSync
import RTestSupport
import Testing
@testable import RStore
@testable import RPhone

private final class ScriptedDelegate: TaskDelegating, @unchecked Sendable {
    private let lock = NSLock()
    private var briefs: [String] = []
    private var stops: [TaskID] = []
    private var flushesAtStart: [Int] = []
    private let sync: FakeSync, engine: TaskID

    init(sync: FakeSync, engine: TaskID = "eng1") { self.sync = sync; self.engine = engine }

    var started: [String] { lock.withLock { briefs } }
    var stopped: [TaskID] { lock.withLock { stops } }
    /// How many flushes had reached iCloud when each start began.
    var flushesBeforeStart: [Int] { lock.withLock { flushesAtStart } }

    var running: Set<TaskID> { [] }
    func start(brief: String, userWords: String, history: [NeutralMessage], from: TaskID?) async throws -> BackgroundSummary {
        lock.withLock { briefs.append(brief); flushesAtStart.append(sync.flushedBatches.count) }
        await Task.yield()
        return BackgroundSummary(id: engine, title: "Plan trip", status: .running)
    }
    func list() async -> [BackgroundSummary] { [] }
    func summary(_ id: TaskID) async -> BackgroundSummary? { nil }
    func steer(_ id: TaskID, _ text: String) async throws {}
    func stop(_ id: TaskID) async throws { lock.withLock { stops.append(id) } }
}

private final class ScriptedTasks: TaskStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [TaskID: TaskRecord] = [:]

    init(_ records: [TaskRecord] = []) { self.records = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }) }

    func create(_ record: TaskRecord, events: [RickEvent]) async throws -> TaskRecord { record }
    func update(_ id: TaskID, _ change: @Sendable (inout TaskRecord) throws -> [RickEvent]) async throws -> TaskRecord? { nil }
    func task(_ id: TaskID) async throws -> TaskRecord? { lock.withLock { records[id] } }
    func recent(limit: Int, excluding origin: String?) async throws -> [TaskRecord] { [] }
    func recoverInterrupted() async throws {}
}

/// The engine's event stream for one task, fed by the test.
private final class Feed: Sendable {
    let events: AsyncStream<EventEnvelope>
    private let continuation: AsyncStream<EventEnvelope>.Continuation

    init() { (events, continuation) = AsyncStream<EventEnvelope>.makeStream() }

    var subscription: EventSubscription { EventSubscription(truncated: false, events: events) }
    func send(_ event: RickEvent, seq: UInt64) { continuation.yield(EventEnvelope(seq: seq, taskID: "eng1", turnID: nil, at: Date(timeIntervalSince1970: 1_800_000_000), event: event)) }
}

@MainActor private final class RefusingPresenter: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .deny }
}

private let clock = Date(timeIntervalSince1970: 1_800_000_000)
private let key = SyncKey(.macTask, SyncName.task("t1"))

/// A Mac with one phone task row in the database, a scripted engine and iCloud that answers `flush` as the test says.
@MainActor private final class Rig {
    let database = try! RickDatabase.inMemory()
    let sync: FakeSync
    let delegate: ScriptedDelegate
    let feed = Feed()
    let relay: MacWorkRelay

    init(answer: SyncSendResult = .saved, engineRecords: [TaskRecord] = []) throws {
        sync = FakeSync(answer: answer)
        delegate = ScriptedDelegate(sync: sync)
        let settings = ConfigFile(url: TestScratch.url("settings-\(UUID().uuidString).json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let approver = Approver(settings: settings, presenter: RefusingPresenter(), sessionPass: .declined)
        let feed = feed
        relay = MacWorkRelay(sync: sync, database: database, delegate: delegate, tasks: ScriptedTasks(engineRecords), engineEvents: { _, _ in feed.subscription }, approver: approver,
                             device: MacDeviceInfo(id: "mac1", name: "Ada's Mac", model: "Mac", appVersion: "1"), now: { clock })
    }

    /// A phone-origin task row as the phone writes it.
    func insertTask(state: String = "requested", claimedBy: String? = nil, engine: String? = nil, cancel: Bool = false, age: TimeInterval = 60) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO mac_task (id, origin, goal, state, claimed_by, engine_task, cancel_requested, created_at, updated_at) VALUES ('t1', 'phone', 'Book flights', ?, ?, ?, ?, ?, ?)",
                           arguments: [state, claimedBy, engine, cancel, clock.addingTimeInterval(-age), clock.addingTimeInterval(-age)])
        }
    }

    struct Stored: Sendable { var state: String, claimedBy: String?, engine: String?, progress: String, outcome: String? }

    func row() async throws -> Stored {
        try await database.reader.read { db in
            let found = try Row.fetchOne(db, sql: "SELECT state, claimed_by, engine_task, progress, outcome FROM mac_task WHERE id = 't1'")
            let row = try #require(found)
            return Stored(state: row["state"], claimedBy: row["claimed_by"], engine: row["engine_task"], progress: row["progress"], outcome: row["outcome"])
        }
    }

    func stepCount() async throws -> Int { try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM mac_step") ?? 0 } }

    func requestCancel() async throws { try await database.writer.write { try $0.execute(sql: "UPDATE mac_task SET cancel_requested = 1 WHERE id = 't1'") } }

    /// Claims the task through a sync notification and returns once the engine has started.
    func claimed() async throws {
        try await insertTask()
        await relay.synced([key])
    }

    func until(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<1_200 { if try await condition() { return true }; try await Task.sleep(for: .milliseconds(5)) }
        return false
    }
}

@MainActor @Test func aRequestedTaskIsClaimedThenTheEngineStartsOnce() async throws {
    let rig = try Rig()
    try await rig.claimed()
    #expect(rig.delegate.started == ["Book flights"])
    #expect(rig.delegate.flushesBeforeStart == [1], "the engine starts after iCloud accepted the claim")
    #expect(rig.sync.flushedBatches.first == [key])
    let row = try await rig.row()
    #expect(row.state == "claimed")
    #expect(row.claimedBy == "mac1")
    #expect(row.engine == "eng1")
    await rig.relay.stop()
}

@MainActor @Test func aMacThatLosesTheClaimStartsNothingAndWritesNothingMore() async throws {
    let rig = try Rig(answer: .conflict)
    try await rig.claimed()
    #expect(rig.delegate.started.isEmpty)
    #expect(rig.sync.flushedBatches == [[key]], "only the claim itself was sent")
    #expect(rig.sync.enqueuedKeys == [key])
    #expect(rig.sync.fetchReasons == [.push], "it asks for the winner's record instead")
    let row = try await rig.row()
    #expect(row.state == "requested")
    #expect(row.claimedBy == nil)
    #expect(row.engine == nil)
    #expect(try await rig.stepCount() == 0)
    await rig.relay.stop()
}

@MainActor @Test func theSameRequestDeliveredTwiceStartsTheEngineOnce() async throws {
    let rig = try Rig()
    try await rig.insertTask()
    await rig.relay.synced([key])
    await rig.relay.synced([key])
    #expect(rig.delegate.started.count == 1)
    await rig.relay.stop()
}

@MainActor @Test func theSameRequestDeliveredAtTheSameTimeStartsTheEngineOnce() async throws {
    let rig = try Rig()
    try await rig.insertTask()
    async let first: Void = rig.relay.synced([key])
    async let second: Void = rig.relay.synced([key])
    async let third: Void = rig.relay.synced([key])
    _ = await (first, second, third)
    #expect(rig.delegate.started.count == 1)
    #expect(rig.sync.flushedBatches.count == 1, "one claim was sent")
    await rig.relay.stop()
}

@MainActor @Test func aCancelRequestedBeforeTheClaimCancelsWithoutStarting() async throws {
    let rig = try Rig()
    try await rig.insertTask(cancel: true)
    await rig.relay.synced([key])
    #expect(rig.delegate.started.isEmpty)
    let row = try await rig.row()
    #expect(row.state == "cancelled")
    #expect(row.claimedBy == nil)
    await rig.relay.stop()
}

@MainActor @Test func aCancelAfterTheClaimReachesTheEnginesStop() async throws {
    let rig = try Rig()
    try await rig.claimed()
    try await rig.requestCancel()
    await rig.relay.synced([key])
    await rig.relay.synced([key])
    #expect(rig.delegate.stopped == ["eng1"], "one stop, however often the notice arrives")
    #expect(rig.delegate.started.count == 1)
    await rig.relay.stop()
}

@MainActor @Test func aRequestOlderThanTheQueueExpiryIsCancelledWithTheExpiryNote() async throws {
    let rig = try Rig()
    try await rig.insertTask(age: WorkLimits.queueExpiry + 1)
    await rig.relay.synced([key])
    #expect(rig.delegate.started.isEmpty)
    let row = try await rig.row()
    #expect(row.state == "cancelled")
    #expect(row.progress == "Expired while your Mac was asleep")
    await rig.relay.stop()
}

@MainActor @Test func aRequestExactlyAtTheQueueExpiryIsStillRun() async throws {
    let rig = try Rig()
    try await rig.insertTask(age: WorkLimits.queueExpiry)
    await rig.relay.synced([key])
    #expect(rig.delegate.started.count == 1)
    await rig.relay.stop()
}

@MainActor @Test func afterARestartAClaimedTaskWhoseEngineTaskIsGoneIsInterruptedNotStartedAgain() async throws {
    let rig = try Rig()
    try await rig.insertTask(state: "claimed", claimedBy: "mac1", engine: "gone")
    await rig.relay.start()
    #expect(rig.delegate.started.isEmpty)
    let row = try await rig.row()
    #expect(row.state == "failed")
    #expect(row.outcome == TaskOutcome.interrupted.rawValue)
    #expect(row.progress == "Rick restarted before this task began.")
    await rig.relay.stop()
}

@MainActor @Test func afterARestartAClaimedTaskTheEngineStillHasIsFollowedNotStartedAgain() async throws {
    let rig = try Rig(engineRecords: [TaskRecord(id: "eng1", origin: "phone", goal: "Book flights")])
    try await rig.insertTask(state: "claimed", claimedBy: "mac1", engine: "eng1")
    await rig.relay.start()
    #expect(rig.delegate.started.isEmpty)
    #expect(try await rig.row().state == "claimed")
    await rig.relay.stop()
}

@MainActor @Test func stepsAreWrittenAtMostOneBatchPerFlush() async throws {
    let rig = try Rig()
    try await rig.claimed()
    var seq: UInt64 = 0
    func send(_ event: RickEvent) { seq += 1; rig.feed.send(event, seq: seq) }
    for number in 1...60 { send(.toolStarted(name: "files", id: "c\(number)", argument: "read \(number)")) }
    send(.approvalRequested(id: "a1", tool: "files", action: "trash", summary: "Trash", risk: .reversibleWrite, expiresAt: clock.addingTimeInterval(600)))
    let flushed = try await rig.until { try await rig.stepCount() > WorkLimits.stepsPerBatch }
    #expect(flushed)
    // The first step goes out alone and at once; the approval then forces the next flush, which holds one batch, not the 60 waiting.
    #expect(try await rig.stepCount() == 1 + WorkLimits.stepsPerBatch)
    let steps = rig.sync.flushedBatches.map { $0.filter { $0.type == .macStep }.count }
    #expect(steps.allSatisfy { $0 <= WorkLimits.stepsPerBatch })
    await rig.relay.stop()
}

@MainActor @Test func anIdleTaskWritesNothingAfterItsLastBatchIsOut() async throws {
    let rig = try Rig()
    try await rig.claimed()
    rig.feed.send(.toolStarted(name: "files", id: "c1", argument: "read 1"), seq: 1)
    rig.feed.send(.toolStarted(name: "files", id: "c2", argument: "read 2"), seq: 2)
    rig.feed.send(.toolStarted(name: "files", id: "c3", argument: "read 3"), seq: 3)
    // Step 1 goes out at once; steps 2 and 3 wait for the trailing window, which is the relay's own timing.
    let drained = try await rig.until { try await rig.stepCount() == 3 }
    #expect(drained)
    let enqueued = rig.sync.enqueuedKeys.count, batches = rig.sync.flushedBatches.count
    rig.feed.send(.cutOff, seq: 4)
    try await Task.sleep(for: .seconds(2))
    #expect(rig.sync.enqueuedKeys.count == enqueued, "no timer re-armed itself after the batch was written")
    #expect(rig.sync.flushedBatches.count == batches)
    #expect(try await rig.stepCount() == 3)
    await rig.relay.stop()
}
