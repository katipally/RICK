import Foundation
import RChat
import GRDB
import RHome

/// Naming and JSONL layout of one mirrored chat. See docs/history-mirror.md.
enum HistoryFile {
    static let fileExtension = ".jsonl"
    static let slugLimit = 40

    /// Lowercase ASCII kebab-case of the first of `sources` that has any letter or digit; "chat" when none does.
    static func slug(_ sources: String?...) -> String {
        for source in sources {
            guard let source else { continue }
            var slug = ""
            var pendingHyphen = false
            for character in source.prefix(200).folding(options: .diacriticInsensitive, locale: nil).lowercased() {
                if character.isASCII, character.isLetter || character.isNumber {
                    let hyphen = pendingHyphen && !slug.isEmpty
                    if slug.count + (hyphen ? 2 : 1) > slugLimit { break }
                    if hyphen { slug.append("-") }
                    pendingHyphen = false
                    slug.append(character)
                } else {
                    pendingHyphen = true
                }
            }
            if !slug.isEmpty { return slug }
        }
        return "chat"
    }

    static func name(for segment: Segment, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: segment.startedAt)
        let stamp = String(format: "%04d-%02d-%02d_%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
        return "\(stamp)_\(slug(segment.title, segment.preview))__\(segment.id)\(fileExtension)"
    }

    /// The segment id of a file this code names, nil for anything else. The whole name must match, with ASCII digits and an
    /// uppercase UUID, so a stray file is never taken for ours.
    static func segmentID(inFileName name: String) -> String? {
        name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}_[a-z0-9-]*__(?<id>[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})\.jsonl/).map { String($0.id) }
    }

    static let version = 3

    /// Changes whenever the active messages of a chat change in count, size, order or status, without reading any content
    /// outside SQLite. `segment` limits it to one chat; otherwise every chat with active messages gets one, in one pass.
    static func fingerprints(_ db: Database, segment: String? = nil) throws -> [String: String] {
        // A bound `?1 IS NULL OR segment_id = ?1` cannot use the segment index, so a one-chat call would read every message.
        let rows = try Row.fetchCursor(db, sql: """
            SELECT segment_id,
                   COUNT(*) || ':' || SUM(length(content_json)) || ':' ||
                   SUM((seq + 1) * (length(content_json) * 8 + CASE status
                       WHEN 'streaming' THEN 1 WHEN 'complete' THEN 2 WHEN 'aborted' THEN 3 WHEN 'interrupted' THEN 4
                       WHEN 'truncated' THEN 5 WHEN 'error' THEN 6 ELSE 7 END))
            FROM message WHERE active = 1\(segment == nil ? "" : " AND segment_id = ?") GROUP BY segment_id
            """, arguments: StatementArguments(segment.map { [$0] } ?? []))
        var result: [String: String] = [:]
        while let row = try rows.next() {
            do { result[try row.decode(atIndex: 0)] = try row.decode(atIndex: 1) } catch { RickLog.error("Skipped unreadable chat fingerprint: \(error.localizedDescription)") }
        }
        return result
    }

    /// The weight `fingerprints` gives a status in SQL; `HistoryMirror` computes the same fingerprint from rows it already read, so the two must agree.
    static func statusWeight(_ status: String) -> Int {
        switch status {
        case "streaming": 1
        case "complete": 2
        case "aborted": 3
        case "interrupted": 4
        case "truncated": 5
        case "error": 6
        default: 7
        }
    }

    /// The fingerprint a file's header line carries, nil when the line is not a header.
    static func fingerprint(inHeader line: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["fingerprint"] as? String
    }

    static func header(_ segment: Segment, fingerprint: String, timeZone: TimeZone) -> Data {
        line([
            "type": "chat", "version": version, "id": segment.id,
            "title": segment.title ?? segment.preview, "source": segment.source,
            "created_at": iso(segment.startedAt, timeZone), "updated_at": iso(segment.lastActivityAt, timeZone),
            "message_count": segment.messageCount, "fingerprint": fingerprint
        ])
    }

    static func message(_ record: MessageRecord, home: RickHome, timeZone: TimeZone) -> Data {
        line([
            "type": "message", "id": record.id, "seq": record.seq, "role": record.role, "status": record.status,
            "created_at": iso(record.createdAt, timeZone),
            "content": decodeContent(record.contentJson).map { block($0, home: home) }
        ])
    }

    private static func block(_ block: ContentBlock, home: RickHome) -> [String: Any] {
        switch block {
        case .text(let text):
            return ["type": "text", "text": text]
        case .thinking(let text, _):
            return ["type": "thinking", "text": text]
        case .failure(let message):
            return ["type": "failure", "message": message]
        case .tool(let step):
            let milliseconds = step.duration.flatMap { $0.isFinite ? Int(($0 * 1000).rounded()) : nil }
            return ["type": "tool", "name": step.name, "argument": step.argument, "status": step.status.rawValue, "result": step.result,
                    "duration_ms": milliseconds.map { $0 as Any } ?? NSNull()]
        case .widget(let card):
            return ["type": "widget", "id": card.id, "text": card.fallback]
        case .mention(let mention):
            return ["type": "mention", "kind": mention.kind.rawValue, "name": mention.name, "text": mention.text]
        case .replay(let replay):
            return ["type": "replay", "entries": replay.entries.count]
        case .image(let image):
            if let file = image.file {
                return ["type": "image", "path": home.relativePath(home.attachments.appendingPathComponent(file))]
            }
            let padding = image.base64Data.reversed().prefix { $0 == "=" }.count
            return ["type": "image", "inline": true, "bytes": image.base64Data.utf8.count / 4 * 3 - padding]
        }
    }

    /// Keys are sorted and slashes stay readable, so one line is the same bytes every time it is written.
    private static func line(_ object: [String: Any]) -> Data {
        var data = escapingLineSeparators((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data())
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// U+2028, U+2029 and U+0085 are valid raw in JSON, but many readers (Python's splitlines, for one) split lines on them.
    private static func escapingLineSeparators(_ data: Data) -> Data {
        guard data.contains(where: { $0 == 0xE2 || $0 == 0xC2 }) else { return data }
        var out = Data(capacity: data.count)
        var index = data.startIndex
        while index < data.endIndex {
            let byte = data[index]
            if byte == 0xE2, index + 2 < data.endIndex, data[index + 1] == 0x80, data[index + 2] & 0xFE == 0xA8 {
                out.append(contentsOf: Array((data[index + 2] == 0xA8 ? #"\u2028"# : #"\u2029"#).utf8))
                index += 3
            } else if byte == 0xC2, index + 1 < data.endIndex, data[index + 1] == 0x85 {
                out.append(contentsOf: Array(#"\u0085"#.utf8))
                index += 2
            } else {
                out.append(byte)
                index += 1
            }
        }
        return out
    }

    static func iso(_ date: Date, _ timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone))
    }
}
