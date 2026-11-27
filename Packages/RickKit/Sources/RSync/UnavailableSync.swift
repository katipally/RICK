import Foundation

/// Used when sync is switched off (`-RickSync off`). It never touches CloudKit and never throws, so every caller keeps working without a branch.
public struct UnavailableSync: Syncing {
    private let reason: SyncUnavailable

    public init(reason: SyncUnavailable = .disabled) { self.reason = reason }

    public var status: AsyncStream<SyncStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { $0.yield(.unavailable(reason)) }
    }

    public func start() async {}
    public func stop() async {}
    public func fetchNow(_ reason: SyncFetchReason) async {}
    public func enqueue(_ keys: [SyncKey]) async {}
    public func flush(_ keys: [SyncKey]) async -> [SyncKey: SyncSendResult] { Dictionary(keys.map { ($0, SyncSendResult.failed("sync is off")) }, uniquingKeysWith: { first, _ in first }) }
    public func addSink(_ sink: any SyncChangeSink) async {}
    public func eraseRemote() async throws {}
}
