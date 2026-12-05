import Foundation
import GRDB
import RChat
import RCore
import RHome

extension RickDatabase {
    static let priorLookback = 200

    /// The person's own typed chat messages after `mark` (segments whose source is one of `sources`), oldest first, at most `limit`, each with its surface
    /// (`message_via.channel`, else the segment source) and Rick's reply just before it in the same segment (`prior`), or `priorWithheld` when anything the model that wrote
    /// that reply still had in context held outside content: the newest fold's summary, a reply since it with a tool step that `readsOutsideContent`, or a user message since it that `carriesOutside`.
    /// A message from before the newest fold is always withheld, since the summary its reply was written over is gone.
    /// Replies, summaries, replaced rows, a task report and every other source's conversations (tasks, watches and old routines, the command line, evals, agents) are left out as the person's words.
    /// A message that carries an image, file, photo or window is returned with `hasAttachments` set, so the caller can step past it.
    /// O(log M + limit) for the messages on the `(created_at, id)` order of M messages, plus, per segment in the window, O(log M + K) on the `(segment_id, seq)` key for the K rows
    /// from the newest fold to the newest message asked, each decoded once: no more than the model itself still reads.
    public func userMessages(after mark: ReflectMark?, limit: Int, sources: [String] = ["notch", "voice", "phone"]) async throws -> [MemoryOps.Message] {
        // A mark that went through a file can sit a hair under the millisecond the database stored; half a millisecond more keeps the mark's own message from coming back.
        let from = mark?.createdAt.addingTimeInterval(0.0005) ?? .distantPast
        return try await reader.read { db -> [MemoryOps.Message] in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id, m.created_at, m.content_json, m.segment_id, m.seq, v.channel, s.source FROM message m JOIN segment s ON s.id = m.segment_id
                LEFT JOIN message_via v ON v.message_id = m.id
                WHERE m.role = 'user' AND m.kind = 'chat' AND m.active = 1 AND s.source IN (\(databaseQuestionMarks(count: sources.count)))
                  AND (m.created_at, m.id) > (?, ?)
                ORDER BY m.created_at, m.id LIMIT ?
                """, arguments: StatementArguments(sources) + [from, mark?.messageID ?? "", max(limit, 0)])
            var messages = rows.map { row -> MemoryOps.Message in
                let blocks = decodeContent(row["content_json"])
                let attached = blocks.contains { block in
                    switch block {
                    case .image: true
                    case .mention(let mention): [.file, .photo, .window].contains(mention.kind)
                    default: false
                    }
                }
                let channel: String? = row["channel"]
                return MemoryOps.Message(id: row["id"], text: blocks.typedWords, at: row["created_at"], hasAttachments: attached, surface: channel ?? row["source"])
            }
            var bySegment: [String: [(index: Int, seq: Int)]] = [:]
            for (index, row) in rows.enumerated() {
                let segment: String = row["segment_id"], seq: Int = row["seq"]
                bySegment[segment, default: []].append((index, seq))
            }
            for (segment, asked) in bySegment {
                let asked = asked.sorted { $0.seq < $1.seq }
                let fold = try String.fetchOne(db, sql: "SELECT fold_json FROM segment WHERE id = ?", arguments: [segment])
                    .flatMap { try? JSONDecoder().decode(SavedFold.self, from: Data($0.utf8)) }
                let boundary = fold?.boundary ?? -1
                let rows = try Row.fetchAll(db, sql: """
                    SELECT m.seq, m.role, m.status, m.content_json, m.context, r.value AS rating, r.reason FROM message m LEFT JOIN message_rating r ON r.message_id = m.id
                    WHERE m.segment_id = ? AND m.seq > ? AND m.seq < ? AND m.role IN ('user', 'assistant') AND m.kind = 'chat' AND m.active = 1
                    ORDER BY m.seq
                    """, arguments: [segment, boundary, asked[asked.count - 1].seq])
                var tainted = fold.map { $0.fold.outside ?? true } ?? false, prior: MemoryOps.Message.Prior?, next = 0
                for (index, seq) in asked {
                    // Before the newest fold the reply was written over a summary that is no longer kept, so it cannot be shown to be clean.
                    guard seq > boundary else { messages[index].priorWithheld = true; continue }
                    while next < rows.count, (rows[next]["seq"] as Int) < seq {
                        let row = rows[next], blocks = decodeContent(row["content_json"])
                        next += 1
                        if (row["role"] as String) == "user" {
                            tainted = tainted || Self.carriesOutside(blocks, context: row["context"])
                            continue
                        }
                        // A task report is for the person and never reaches the model, so it neither taints a later reply nor stands as one.
                        guard !blocks.isTaskReport else { continue }
                        let steps = blocks.compactMap { block -> ToolStep? in if case .tool(let step) = block { return step }; return nil }
                        tainted = tainted || steps.contains(where: \.readsOutsideContent)
                        prior = Self.prior(blocks, steps: steps, status: row["status"], feedback: Self.feedback(value: row["rating"], reason: row["reason"]))
                    }
                    messages[index].prior = prior
                    messages[index].priorWithheld = prior != nil && tainted
                }
            }
            return messages
        }
    }

    /// The part of `segment.fold_json` the taint check reads: where the newest fold ends and whether what it folded held outside content (nil, from before that was kept, counts as yes).
    private struct SavedFold: Decodable {
        struct Summary: Decodable { var outside: Bool? }
        var fold: Summary
        var boundary: Int
    }

    /// Whether a user message put outside content into the chat's context: an image, a file, photo or window, an attached file's text, quoted or forwarded text, or Rick's glance at the screen,
    /// which the turn context it was sent with records.
    private static func carriesOutside(_ blocks: [ContentBlock], context: String?) -> Bool {
        context?.contains(RChat.TurnContext.glanceNote) == true || blocks.contains { block in
            switch block {
            case .image: true
            case .mention(let mention): [.file, .photo, .window].contains(mention.kind)
            case .text(let text): text.hasPrefix(AttachedFile.marker) || text.contains(QuotedText.marker)
            default: false
            }
        }
    }

    private static func feedback(value: Int?, reason: String?) -> String {
        switch MessageRating.Value(rawValue: value ?? 0) {
        case .up: "up"
        case .down: reason.map { "down: " + $0 } ?? "down"
        case nil: ""
        }
    }

    /// The reply as the reflect pass is shown it: its text, how it ended, up to 8 tools as `name action: status`, and the person's rating of it.
    private static func prior(_ blocks: [ContentBlock], steps: [ToolStep], status: String, feedback: String) -> MemoryOps.Message.Prior {
        let text = blocks.compactMap { block -> String? in if case .text(let text) = block { return text }; return nil }.joined(separator: "\n")
        let end = switch status {
        case "complete": "complete"
        case "error": "failed"
        default: "stopped"
        }
        let tools = steps.prefix(8).map { step in
            let action = step.argument.split(separator: " ", maxSplits: 1).first.map { " " + $0 } ?? ""
            return step.name + action + ": " + step.status.rawValue
        }
        return MemoryOps.Message.Prior(text: text, end: end, tools: tools.joined(separator: "; "), feedback: feedback)
    }
}
