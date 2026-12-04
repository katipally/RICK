import CloudKit
import Foundation
import GRDB
import RHome
import RStore

/// The one `CKSyncEngine` of the process, on the private database. It never builds a `CKContainer` until an account is known to be ready, so a build without iCloud
/// (no entitlement, no account, a test host) runs on local data alone and picks sync up when an account appears. The engine's delegate side is in `SyncEngineDelegate.swift`
/// and the apply path in `SyncApply.swift`.
///
/// Local edits reach the engine through `sync_outbox`: a commit that touches it wakes a trailing debounce (2 s, 10 s at most), which hands new rows to the engine as
/// pending changes. Chat rows do not wait for it: a quarter second after the first one they are handed over and sent on their own. The engine then asks for batches, and the coordinator encodes each record from the latest local row.
public actor SyncCoordinator: Syncing {
    public nonisolated let status: AsyncStream<SyncStatus>
    private let publisher: AsyncStream<SyncStatus>.Continuation

    let database: RickDatabase
    let scratch: URL
    let codecs: [SyncType: any RecordCodec]
    let options: SyncOptions
    let account: any SyncAccountProviding
    private let container: @Sendable () -> CKContainer

    var engine: CKSyncEngine?
    /// Digest of the account `engine` was made for. Every engine that starts without saved state reports a `.signIn` for the account it was made for, which is no change.
    var engineAccount: String?
    var ready = false
    var sinks: [any SyncChangeSink] = []
    var current = SyncStatus.unavailable(.disabled)
    var lastSynced: Date?
    /// The newest engine state not yet written, and the timer that writes it.
    var heldState: CKSyncEngine.State.Serialization?
    var stateTimer: Task<Void, Never>?

    private var started = false
    private var evaluating = false
    private var evaluateAgain = false
    private var watchers: [Task<Void, Never>] = []
    private var outboxWatcher: Task<Void, Never>?
    private var debounce: Task<Void, Never>?
    private var chatDebounce: Task<Void, Never>?
    private var firstEdit: ContinuousClock.Instant?
    private var lastFetch: Date?
    /// Sends a batch of records to the peer over the direct link; nil while there is no link.
    var linkOut: (@Sendable (Data) async -> Bool)?
    /// Newest outbox row already offered to the link, so a row is encoded for it once.
    var linkedSeq: Int64 = 0
    var linkSending = false
    var linkAgain = false
    /// Newest outbox row already handed to the engine. A replaced row gets a new `seq`, so an edit is handed again.
    var handedSeq: Int64 = 0
    /// Pending changes the engine holds at most; more are handed as it drains, so each batch walks a short list.
    private let handLimit = 1_000
    private static let chatRows = 100
    /// A foreground fetch this soon after the last one costs a request for nothing.
    private static let activateGap: TimeInterval = 3

    var batchLimit: Int
    var notBefore: Date?
    /// Outbox `seq` of each record in the batch being sent, so a send removes only the row it sent.
    var inFlight: [CKRecord.ID: Int64] = [:]
    var spilled: [CKRecord.ID: URL] = [:]
    var waitingOnParent: Set<CKRecord.ID> = []
    var forceAsset: Set<CKRecord.ID> = []
    var attempts: [CKRecord.ID: Int] = [:]
    var quotaBlocked: Set<CKRecord.ID> = []
    var flushing: Set<CKRecord.ID> = []
    var flushResults: [CKRecord.ID: SyncSendResult] = [:]

    enum Reconcile { case expired, collecting(Set<String>) }
    var reconciling: [SyncZone: Reconcile] = [:]

    public init(database: RickDatabase, home: RickHome, codecs: [any RecordCodec], options: SyncOptions = SyncOptions(),
                container: @escaping @Sendable () -> CKContainer = { CKContainer(identifier: SyncZone.containerID) },
                account: (any SyncAccountProviding)? = nil) {
        let stream = AsyncStream.makeStream(of: SyncStatus.self, bufferingPolicy: .bufferingNewest(1))
        stream.continuation.yield(.unavailable(.disabled))
        status = stream.stream
        publisher = stream.continuation
        self.database = database
        scratch = home.root.appendingPathComponent("sync-scratch", isDirectory: true)
        self.codecs = Dictionary(codecs.map { ($0.type, $0) }, uniquingKeysWith: { first, _ in first })
        self.options = options
        self.container = container
        self.account = account ?? LiveSyncAccount(container: container)
        batchLimit = options.batchRecords
    }

    func publish(_ next: SyncStatus) {
        guard next != current else { return }
        current = next
        publisher.yield(next)
    }

    func settle() {
        publish(quotaBlocked.isEmpty ? .idle(lastSynced: lastSynced) : .error(String(localized: "iCloud storage is full.")))
    }

    /// A send that failed only because a newer server copy won: the record codecs resolve it on the next fetch, so it is not a problem to report.
    static func isConflictOnly(_ error: any Error) -> Bool {
        guard let error = error as? CKError else { return false }
        if error.code == .serverRecordChanged { return true }
        guard error.code == .partialFailure, let items = error.partialErrorsByItemID, !items.isEmpty else { return false }
        // The atomic batch rejects the records that sat beside the conflicting one with `batchRequestFailed`.
        return items.values.allSatisfy { ($0 as? CKError).map { [.serverRecordChanged, .batchRequestFailed].contains($0.code) } == true }
    }

    /// A failure becomes a status, and a `retryAfter` from CloudKit holds back manual fetches and flushes until it passes.
    func note(_ error: any Error) {
        guard (error as? CKError)?.code != .operationCancelled else { return }
        guard !Self.isConflictOnly(error) else { return RickLog.info("iCloud sync kept the newer server copy") }
        if let seconds = (error as? CKError)?.retryAfterSeconds { notBefore = Date.now.addingTimeInterval(seconds) }
        RickLog.error("iCloud sync failed: \(RickLog.kind(error), privacy: .public)")
        publish(SyncStatus(failure: error))
    }

    /// Until when iCloud asked this device to hold off, if it did.
    public var holdUntil: Date? { notBefore }

    func zone(of id: CKRecordZone.ID) -> SyncZone? { SyncZone.allCases.first { $0.id == id } }

    // MARK: lifecycle

    /// Returns at once and is safe to call twice. The account is read, and the engine made, on the coordinator's own tasks.
    public func start() async {
        guard !started else { return }
        started = true
        try? FileManager.default.removeItem(at: scratch)
        watchers = [
            Task { await self.evaluate() },
            Task { for await _ in self.account.changes { await self.evaluate() } },
        ]
    }

    public func stop() async {
        guard started else { return }
        started = false
        for watcher in watchers + [outboxWatcher, debounce, chatDebounce].compactMap({ $0 }) { watcher.cancel() }
        watchers = []
        outboxWatcher = nil
        await saveState()
        let old = dropEngine()
        publish(.unavailable(.disabled))
        await old?.cancelOperations()
    }

    /// Forgets the engine and everything tied to it. The saved engine state stays on disk for the next engine.
    @discardableResult
    func dropEngine() -> CKSyncEngine? {
        let old = engine
        engine = nil
        engineAccount = nil
        ready = false
        handedSeq = 0
        debounce?.cancel()
        debounce = nil
        chatDebounce?.cancel()
        chatDebounce = nil
        firstEdit = nil
        inFlight = [:]
        waitingOnParent = []
        attempts = [:]
        reconciling = [:]
        for file in spilled.values { try? FileManager.default.removeItem(at: file) }
        spilled = [:]
        return old
    }

    /// Reads the account and brings the engine up or puts sync to sleep. Runs again when the account changes, so sync resumes without a relaunch.
    func evaluate() async {
        guard started else { return }
        guard !evaluating else { evaluateAgain = true; return }
        evaluating = true
        defer { evaluating = false }
        repeat {
            evaluateAgain = false
            if let reason = await account.status() {
                ready = false
                debounce?.cancel()
                publish(.unavailable(reason))
                continue
            }
            do { try await bringUp() } catch {
                RickLog.error("iCloud sync could not start: \(RickLog.kind(error), privacy: .public)")
                publish(SyncStatus(failure: error))
            }
        } while evaluateAgain && started
    }

    private func bringUp() async throws {
        guard started else { return }
        if engine == nil {
            let user = try await account.userRecordName()
            guard started, engine == nil else { return }
            try await adopt(userRecordName: user)
            let made = try await makeEngine()
            guard started else { return }
            engine = made
            engineAccount = SyncAccountID.hash(user)
        }
        ready = true
        if outboxWatcher == nil {
            outboxWatcher = Task { for await _ in SyncOutbox.changes(in: self.database) { self.signal() } }
        }
        settle()
        await pushPending()
    }

    /// Remembers which account this install syncs with. A different account starts clean (CloudKit knows nothing of this install's records) and the local data is queued
    /// again, so nothing is lost. Existing local rows are queued once per type, so history made before sync was on reaches iCloud.
    private func adopt(userRecordName: String) async throws {
        let hash = SyncAccountID.hash(userRecordName), types = Set(codecs.keys)
        try await database.writer.write { db in
            let stored = try SyncStore.text(SyncStateKey.account, in: db)
            if let stored, stored != hash { try SyncStore.forgetRemote(in: db) }
            if stored != hash { try SyncStore.set(SyncStateKey.account, text: hash, in: db) }
            let done = try SyncStore.names(SyncStateKey.backfill, in: db)
            let todo = types.filter { !done.contains($0.rawValue) }
            guard !todo.isEmpty else { return }
            try SyncOutbox.backfill(todo, in: db)
            try SyncStore.addNames(SyncStateKey.backfill, todo.map(\.rawValue), in: db)
        }
    }

    private func makeEngine() async throws -> CKSyncEngine {
        let (saved, zones) = try await database.reader.read { db in
            (try SyncStore.value(SyncStateKey.engine, in: db), try SyncStore.names(SyncStateKey.zonesReady, in: db))
        }
        let state = saved.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let engine = CKSyncEngine(CKSyncEngine.Configuration(database: container().privateCloudDatabase, stateSerialization: state, delegate: self))
        let missing = SyncZone.allCases.filter { !zones.contains($0.rawValue) }
        if !missing.isEmpty { engine.state.add(pendingDatabaseChanges: missing.map { .saveZone(CKRecordZone(zoneID: $0.id)) }) }
        return engine
    }

    // MARK: handing local edits to the engine

    /// One ending `Task` per burst of edits: it waits `debounce` after the newest edit, and never longer than `maxWait` after the first.
    func signal() {
        if linkOut != nil { Task { await self.sendLinked() } }
        guard ready else { return }
        if chatDebounce == nil {
            chatDebounce = Task {
                guard (try? await Task.sleep(for: self.options.chatDebounce)) != nil else { return }
                await self.drainChat()
            }
        }
        let first = firstEdit ?? ContinuousClock.now
        firstEdit = first
        let wait = min(options.debounce, max(.zero, options.maxWait - (ContinuousClock.now - first)))
        debounce?.cancel()
        debounce = Task {
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            await self.drain()
        }
    }

    private func drain() async {
        firstEdit = nil
        debounce = nil
        await pushPending()
    }

    /// Hands the chat rows queued since `handedSeq` to the engine and sends them at once, ahead of the bulk debounce. They stay in the queue, so `pushPending` hands them again
    /// without harm if they are still pending. Reads at most `chatRows` rows, O(rows after `handedSeq` + chatRows).
    private func drainChat() async {
        chatDebounce = nil
        guard ready, let engine else { return }
        let from = handedSeq
        do {
            let entries = try await database.reader.read { try SyncOutbox.chat(after: from, limit: Self.chatRows, in: $0) }.filter { codecs[$0.key.type] != nil }
            guard self.engine === engine, !entries.isEmpty else { return }
            engine.state.add(pendingRecordZoneChanges: entries.map { $0.isDelete ? .deleteRecord($0.key.recordID) : .saveRecord($0.key.recordID) })
            sendNow(entries.map(\.key.recordID), via: engine)
        } catch {
            RickLog.error("Could not read the chat outbox: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// Hands outbox rows newer than `handedSeq` to the engine as pending changes, as many as fit under `handLimit`. A rowid range scan, O(log Q + rows handed).
    func pushPending() async {
        guard ready, let engine else { return }
        let room = handLimit - engine.state.pendingRecordZoneChanges.count, from = handedSeq
        guard room > 0 else { return }
        do {
            let entries = try await database.reader.read { try SyncOutbox.next(after: from, limit: room, in: $0) }
            guard self.engine === engine, let last = entries.last else { return }
            handedSeq = last.seq
            // A type without a codec in this process stays queued; it is handed on the launch that has one.
            engine.state.add(pendingRecordZoneChanges: entries.filter { codecs[$0.key.type] != nil }.map {
                $0.isDelete ? .deleteRecord($0.key.recordID) : .saveRecord($0.key.recordID)
            })
        } catch {
            RickLog.error("Could not read the iCloud outbox: \(RickLog.kind(error), privacy: .public)")
        }
    }

    // MARK: Syncing

    /// CKSyncEngine traps an awaited fetch or send made from a task that descends from one of its delegate callbacks, and `Task {}` inherits that lineage. A detached task starts clean.
    static func offDelegate<T: Sendable>(_ call: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task.detached(operation: call).value
    }

    public func fetchNow(_ reason: SyncFetchReason) async {
        guard ready, let engine, notBefore.map({ $0 <= .now }) ?? true else { return }
        // Waking the app twice in a row costs no second request.
        if reason == .activate, let lastFetch, Date.now.timeIntervalSince(lastFetch) < Self.activateGap { return }
        lastFetch = .now
        do { try await Self.offDelegate { try await engine.fetchChanges() } } catch { note(error) }
    }

    public func enqueue(_ keys: [SyncKey]) async {
        guard !keys.isEmpty else { return }
        do { try await database.writer.write { try SyncOutbox.enqueue(keys, in: $0) } } catch {
            RickLog.error("Could not queue records for iCloud: \(RickLog.kind(error), privacy: .public)")
            return
        }
        let urgent = keys.filter(\.type.isPriority).map(\.recordID)
        guard !urgent.isEmpty, ready, let engine else { return }
        await pushPending()
        sendNow(urgent, via: engine)
    }

    /// Sends exactly these records now without waiting for the engine to pick them up, skipping ids it does not hold. Does not wait for the send.
    func sendNow(_ ids: [CKRecord.ID], via engine: CKSyncEngine) {
        let queued = held(ids, by: engine)
        guard !queued.isEmpty else { return }
        Task { try? await Self.offDelegate { try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .recordIDs(queued))) } }
    }

    /// The ids the engine holds as pending. A send scoped to none of them makes CloudKit lock an empty set of zones, so it is not made. O(P + n).
    private func held(_ ids: [CKRecord.ID], by engine: CKSyncEngine) -> [CKRecord.ID] {
        let pending = Set(engine.state.pendingRecordZoneChanges.compactMap { change -> CKRecord.ID? in
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): id
            @unknown default: nil
            }
        })
        return ids.filter(pending.contains)
    }

    /// Sends exactly these records now. A save that loses to a newer server copy reports `.conflict` and is not retried (a lease or a claim must lose when someone else won);
    /// the winning copy reaches this device through the next fetch.
    public func flush(_ keys: [SyncKey]) async -> [SyncKey: SyncSendResult] {
        func all(_ result: SyncSendResult) -> [SyncKey: SyncSendResult] { Dictionary(keys.map { ($0, result) }, uniquingKeysWith: { first, _ in first }) }
        guard ready, let engine else { return all(.failed("iCloud is not available")) }
        if let notBefore, notBefore > .now { return all(.failed("iCloud asked to wait")) }
        let ids = keys.map(\.recordID)
        flushing.formUnion(ids)
        defer {
            flushing.subtract(ids)
            for id in ids { flushResults[id] = nil }
        }
        do {
            try await database.writer.write { try SyncOutbox.enqueue(keys, in: $0) }
            await pushPending()
            let queued = held(ids, by: engine)
            if !queued.isEmpty { try await Self.offDelegate { try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .recordIDs(queued))) } }
        } catch {
            note(error)
            return Dictionary(keys.map { ($0, flushResults[$0.recordID] ?? .failed(RickLog.kind(error))) }, uniquingKeysWith: { first, _ in first })
        }
        return Dictionary(keys.map { ($0, flushResults[$0.recordID] ?? .failed("not sent")) }, uniquingKeysWith: { first, _ in first })
    }

    public func addSink(_ sink: any SyncChangeSink) async { sinks.append(sink) }

    /// Deletes the four zones from iCloud and forgets this install's sync state, then stays off until the next launch: the caller erases local data after this.
    /// Blobs in the default zone belong to `BlobTransfer`.
    public func eraseRemote() async throws {
        guard ready, let engine else { throw SyncUnavailableError() }
        engine.state.add(pendingDatabaseChanges: SyncZone.allCases.map { .deleteZone($0.id) })
        try await Self.offDelegate { try await engine.sendChanges() }
        try await database.writer.write { try SyncStore.forgetRemote(in: $0) }
        await stop()
    }
}
