import Foundation
import RChat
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

    /// The segment id of a file this code names, nil for anything else. Names are matched whole, so a stray file is never taken for ours.
    static func segmentID(inFileName name: String) -> String? {
        guard name.hasSuffix(fileExtension), let separator = name.range(of: "__", options: .backwards) else { return nil }
        let id = name[separator.upperBound...].dropLast(fileExtension.count)
        guard id.count == 36, id.allSatisfy({ $0.isHexDigit || $0 == "-" }),
              name[..<separator.lowerBound].wholeMatch(of: /\d{4}-\d{2}-\d{2}_\d{4}_[a-z0-9-]*/) != nil else { return nil }
        return String(id)
    }

    static func header(_ segment: Segment, timeZone: TimeZone) -> Data {
        line([
            "type": "chat", "version": 1, "id": segment.id,
            "title": segment.title ?? segment.preview,
            "created_at": iso(segment.startedAt, timeZone), "updated_at": iso(segment.lastActivityAt, timeZone),
            "message_count": segment.messageCount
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
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static func iso(_ date: Date, _ timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone))
    }
}
