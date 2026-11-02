import Foundation
import RChat
import RStore

/// A task and its events as one JSON document for a person to keep. Text that looks like a credential is replaced, as in the audit log.
enum SessionExport {
    static let maxEvents = 20_000
    /// Ids and times that name things, not text a person wrote or a tool returned.
    private static let structural: Set<String> = ["id", "taskID", "turnID", "parentID", "rootID", "at", "createdAt", "updatedAt", "expiresAt"]

    /// O(size of the task): the document is encoded once and walked once.
    static func json(_ record: TaskRecord, events: EventPage, now: Date) throws -> String {
        struct Document: Encodable {
            let format = "rick-session-1", exportedAt: Date, note = "Lines that look like a credential were replaced with [redacted]."
            let task: TaskRecord, events: [EventEnvelope], eventsTruncated: Bool
        }
        let encoded = try EventEnvelope.encoder.encode(Document(exportedAt: now, task: record, events: events.events, eventsTruncated: events.truncated || events.events.count >= maxEvents))
        let clean = scrubbed(try JSONSerialization.jsonObject(with: encoded), key: nil)
        return String(decoding: try JSONSerialization.data(withJSONObject: clean, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) + "\n"
    }

    private static func scrubbed(_ value: Any, key: String?) -> Any {
        switch value {
        case let text as String: key.map(structural.contains) == true ? text : Redaction.redact(text)
        case let list as [Any]: list.map { scrubbed($0, key: key) }
        case let object as [String: Any]: object.reduce(into: [String: Any]()) { $0[$1.key] = scrubbed($1.value, key: $1.key) }
        default: value
        }
    }
}
