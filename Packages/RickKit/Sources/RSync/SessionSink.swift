import Foundation
import GRDB
import RStore

/// Tells `SessionManager` which conversations iCloud or the direct link changed, so every surface that shows a chat can reload it. A message key carries no conversation id, so its conversation is read from the row.
public struct SessionSink: SyncChangeSink {
    private let sessions: SessionManager
    private let database: RickDatabase

    public init(sessions: SessionManager, database: RickDatabase) { self.sessions = sessions; self.database = database }

    /// One indexed read for the message keys of a batch, O(keys log N).
    public func synced(_ keys: Set<SyncKey>) async {
        func local(_ key: SyncKey) -> String { String(key.name.drop { $0 != "-" }.dropFirst()) }
        var segments = Set(keys.filter { $0.type == .segment }.map(local))
        let messages = keys.filter { $0.type == .message }.map(local)
        if !messages.isEmpty {
            let found = (try? await database.reader.read { db in
                try String.fetchAll(db, sql: "SELECT DISTINCT segment_id FROM message WHERE id IN (\(databaseQuestionMarks(count: messages.count)))", arguments: StatementArguments(messages))
            }) ?? []
            segments.formUnion(found)
        }
        if !segments.isEmpty { await sessions.noteRemoteChange(segments) }
    }
}
