import Foundation
import GRDB
import RSync
import RStore

/// A `Syncing` that records what it is asked and answers `flush` from a script, so a test decides what iCloud said.
final class FakeSync: Syncing, @unchecked Sendable {
    private let lock = NSLock()
    private var enqueued: [SyncKey] = []
    private var flushed: [[SyncKey]] = []
    private var fetches: [SyncFetchReason] = []
    private var sinks: [any SyncChangeSink] = []
    private var answer: SyncSendResult
    var status: AsyncStream<SyncStatus> { AsyncStream { $0.yield(.idle(lastSynced: nil)) } }

    init(answer: SyncSendResult = .saved) { self.answer = answer }

    var enqueuedKeys: [SyncKey] { lock.withLock { enqueued } }
    var flushedBatches: [[SyncKey]] { lock.withLock { flushed } }
    var fetchReasons: [SyncFetchReason] { lock.withLock { fetches } }
    var registered: [any SyncChangeSink] { lock.withLock { sinks } }
    func answers(_ next: SyncSendResult) { lock.withLock { answer = next } }

    func start() async {}
    func stop() async {}
    func fetchNow(_ reason: SyncFetchReason) async { lock.withLock { fetches.append(reason) } }
    func enqueue(_ keys: [SyncKey]) async { lock.withLock { enqueued += keys } }
    func flush(_ keys: [SyncKey]) async -> [SyncKey: SyncSendResult] {
        let result = lock.withLock { flushed.append(keys); return answer }
        return Dictionary(keys.map { ($0, result) }, uniquingKeysWith: { first, _ in first })
    }
    func addSink(_ sink: any SyncChangeSink) async { lock.withLock { sinks.append(sink) } }
    func eraseRemote() async throws {}
}
