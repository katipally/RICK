import CloudKit
import Foundation
import GRDB
import RHome
import RStore
import RTestSupport
@testable import RSync

/// One simulated install: its own in-memory database, data root and coordinator. Nothing starts, so no CloudKit object is ever made.
struct Device {
    let database: RickDatabase
    let sessions: SessionManager
    let coordinator: SyncCoordinator
    let routines: RoutineCodec
    let root: URL

    init(extra: (RickDatabase) -> [any RecordCodec] = { _ in [] }, scheduleChanged: @escaping @Sendable () async -> Void = {}, runRequested: @escaping @Sendable (String) async -> Void = { _ in }, proposed: @escaping @Sendable (String) async -> Void = { _ in }) throws {
        database = try RickDatabase.inMemory()
        sessions = SessionManager(database: database)
        root = TestScratch.url("device-\(UUID().uuidString)")
        routines = RoutineCodec(database: database, onScheduleChanged: scheduleChanged, onRunRequested: runRequested, onProposal: proposed)
        coordinator = SyncCoordinator(database: database, home: RickHome(root: root), codecs: [SegmentCodec(), MessageCodec(), RoutineRunCodec(), routines] + extra(database))
    }

    func queued(_ type: SyncType? = nil) async throws -> [String] {
        try await database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT record_name FROM sync_outbox WHERE ? IS NULL OR record_type = ? ORDER BY seq", arguments: [type?.rawValue, type?.rawValue])
        }
    }

    func clocks(_ key: SyncKey) async throws -> [String: Int] { try await database.reader.read { try SyncStore.clocks(of: key, in: $0) } }

    func markSent(_ keys: SyncKey...) async throws {
        try await database.writer.write { db in
            for key in keys { try SyncStore.saveSystemFields(of: CKRecord(recordType: key.type.rawValue, recordID: key.recordID), in: db) }
        }
    }

    /// The record this device would send for `key`.
    func encode(_ key: SyncKey, with codec: any RecordCodec) async throws -> CKRecord {
        try await database.writer.write { db in
            let record = SyncStore.makeRecord(for: key, in: db)
            _ = try codec.encode(key, into: record, in: db)
            return record
        }
    }
}

extension SyncStore {
    static func makeRecord(for key: SyncKey, in db: Database) -> CKRecord { (try? record(for: key, in: db)) ?? CKRecord(recordType: key.type.rawValue, recordID: key.recordID) }
}

/// Polls until `condition` holds, for at most two seconds.
func settles(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
}
