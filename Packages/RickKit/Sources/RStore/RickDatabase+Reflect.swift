import Foundation
import GRDB
import RCore
import RHome

extension RickDatabase {
    static let priorLookback = 200

    /// The person's own typed chat messages after `mark` (segments whose source is `notch` or `voice` only), oldest first, at most `limit`, each with its surface
    /// (`message_via.channel`, else the segment source) and Rick's reply just before it in the same segment (`prior`), or `priorWithheld` when that reply,
    /// or any earlier assistant message of the segment within the last `priorLookback`, has a tool step that `readsOutsideContent`, or the lookback was cut short.
    /// Replies, summaries, replaced rows, a task report and every other source's conversations (tasks, routines, the command line, evals, agents) are left out as the person's words.
    /// A message that carries an image, file, photo or window is returned with `hasAttachments` set, so the caller can step past it.
    /// O(log M + limit) for the messages on the `(created_at, id)` order of M messages, plus O(S * priorLookback) decodes for the S segments in the window.
    public func userMessages(after mark: ReflectMark?, limit: Int) async throws -> [MemoryOps.Message] {
        // A mark that went through a file can sit a hair under the millisecond the database stored; half a millisecond more keeps the mark's own message from coming back.
        let from = mark?.createdAt.addingTimeInterval(0.0005) ?? .distantPast
        return try await reader.read { db -> [MemoryOps.Message] in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id, m.created_at, m.content_json, m.segment_id, m.seq, v.channel, s.source FROM message m JOIN segment s ON s.id = m.segment_id
                LEFT JOIN message_via v ON v.message_id = m.id
                WHERE m.role = 'user' AND m.kind = 'chat' AND m.active = 1 AND s.source IN ('notch', 'voice')
                  AND (m.created_at, m.id) > (?, ?)
                ORDER BY m.created_at, m.id LIMIT ?
                """, arguments: [from, mark?.messageID ?? "", max(limit, 0)])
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
                let replies = try Row.fetchAll(db, sql: """
                    SELECT seq, status, content_json FROM message
                    WHERE segment_id = ? AND role = 'assistant' AND kind = 'chat' AND active = 1 AND seq < ?
                    ORDER BY seq DESC LIMIT ?
                    """, arguments: [segment, asked[asked.count - 1].seq, Self.priorLookback])
                let seqs: [Int] = replies.map { $0["seq"] }
                var tainted = replies.count == Self.priorLookback, prior: MemoryOps.Message.Prior?, next = replies.count - 1
                for (index, seq) in asked {
                    while next >= 0, seqs[next] < seq {
                        let reply = replies[next], blocks = decodeContent(reply["content_json"])
                        next -= 1
                        // A task report is for the person and never reaches the model, so it neither taints a later reply nor stands as one.
                        guard !blocks.isTaskReport else { continue }
                        let steps = blocks.compactMap { block -> ToolStep? in if case .tool(let step) = block { return step }; return nil }
                        tainted = tainted || steps.contains(where: \.readsOutsideContent)
                        prior = Self.prior(blocks, steps: steps, status: reply["status"])
                    }
                    messages[index].prior = prior
                    messages[index].priorWithheld = prior != nil && tainted
                }
            }
            return messages
        }
    }

    /// The reply as the reflect pass is shown it: its text, how it ended, and up to 8 tools as `name action: status`.
    private static func prior(_ blocks: [ContentBlock], steps: [ToolStep], status: String) -> MemoryOps.Message.Prior {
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
        return MemoryOps.Message.Prior(text: text, end: end, tools: tools.joined(separator: "; "))
    }
}
