import Foundation
import GRDB
import RCore
import RHome

extension RickDatabase {
    /// The person's own chat messages after `mark`, oldest first, at most `limit`. Replies, summaries, replaced rows, and the command line's, evals' and agents' conversations are left out.
    /// A message that carries an image, file, photo or window is returned with `hasAttachments` set, so the caller can step past it. Cost is O(log M + limit) on the `(created_at, id)` order of M messages.
    public func userMessages(after mark: ReflectMark?, limit: Int) async throws -> [MemoryOps.Message] {
        // A mark that went through a file can sit a hair under the millisecond the database stored; half a millisecond more keeps the mark's own message from coming back.
        let from = mark?.createdAt.addingTimeInterval(0.0005) ?? .distantPast
        return try await reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.created_at, m.content_json FROM message m JOIN segment s ON s.id = m.segment_id
                WHERE m.role = 'user' AND m.kind = 'chat' AND m.active = 1 AND s.source NOT LIKE 'eval%' AND s.source NOT LIKE 'agent:%' AND s.source != 'cli'
                  AND (m.created_at, m.id) > (?, ?)
                ORDER BY m.created_at, m.id LIMIT ?
                """, arguments: [from, mark?.messageID ?? "", max(limit, 0)]).map { row in
                let blocks = decodeContent(row["content_json"])
                let attached = blocks.contains { block in
                    switch block {
                    case .image: true
                    case .mention(let mention): [.file, .photo, .window].contains(mention.kind)
                    default: false
                    }
                }
                return MemoryOps.Message(id: row["id"], text: blocks.typedWords, at: row["created_at"], hasAttachments: attached)
            }
        }
    }
}
