import Foundation
import GRDB
import RChat
import RHome

/// A file or image the user attached to a saved message. An image has no filename and a text file lives on only as an `Attached file: NAME` block, so both are read back from the messages.
public struct SavedAttachment: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        case image(ImageSource)
        case text(name: String, text: String)
    }

    /// The message and the block's position in it.
    public let id: String
    public let name: String?
    public let date: Date
    public var isImage: Bool { name == nil }

    public init(id: String, name: String?, date: Date) { (self.id, self.name, self.date) = (id, name, date) }

    static let textMarker = "Attached file: "

    /// `Attached file: NAME\nBODY` splits at the first line break; a block without one has an empty body.
    static func split(_ block: String) -> (name: String, text: String)? {
        guard block.hasPrefix(textMarker) else { return nil }
        let rest = block.dropFirst(textMarker.count)
        guard let end = rest.firstIndex(of: "\n") else { return (String(rest), "") }
        return (String(rest[..<end]), String(rest[rest.index(after: end)...]))
    }
}

public enum RecentAttachments {
    /// How many saved messages one read looks through.
    static let scanCap = 60

    /// The newest attachments first. Reads at most `scanCap` messages with one filtered scan, O(M) for M saved messages, then decodes only those.
    public static func list(in database: RickDatabase, limit: Int = 40) async -> [SavedAttachment] {
        let rows = (try? await database.reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, content_json, created_at FROM message
                WHERE role = 'user' AND active = 1 AND kind = 'chat' AND (content_json LIKE '%"image"%' OR content_json LIKE '%Attached file: %')
                ORDER BY created_at DESC LIMIT ?
                """, arguments: [scanCap]).compactMap { row -> (String, String, Date)? in
                do { return (try row.decode(forColumn: "id") as String, try row.decode(forColumn: "content_json") as String, try row.decode(forColumn: "created_at") as Date) }
                catch { RickLog.error("Skipped unreadable saved message: \(error.localizedDescription)"); return nil }
            }
        }) ?? []
        var found: [SavedAttachment] = []
        for (message, json, date) in rows {
            for (index, block) in decodeContent(json).enumerated() {
                switch block {
                case .image: found.append(SavedAttachment(id: "\(message)#\(index)", name: nil, date: date))
                case .text(let text): if let name = SavedAttachment.split(text)?.name { found.append(SavedAttachment(id: "\(message)#\(index)", name: name, date: date)) }
                default: break
                }
            }
            if found.count >= limit { break }
        }
        return Array(found.prefix(limit))
    }

    /// What `id` held, or nil when its message is gone or the stored image file is missing.
    public static func content(of id: String, in database: RickDatabase, store: AttachmentStore) async -> SavedAttachment.Content? {
        let parts = id.split(separator: "#", maxSplits: 1)
        guard parts.count == 2, let index = Int(parts[1]) else { return nil }
        let json = try? await database.reader.read { try String.fetchOne($0, sql: "SELECT content_json FROM message WHERE id = ?", arguments: [String(parts[0])]) }
        guard let json, case let blocks = decodeContent(json), blocks.indices.contains(index) else { return nil }
        switch blocks[index] {
        case .image(let source):
            guard let data = store.data(for: source) else { return nil }
            return .image(ImageSource(mediaType: source.mediaType, base64Data: data.base64EncodedString()))
        case .text(let text):
            return SavedAttachment.split(text).map { .text(name: $0.name, text: $0.text) }
        default:
            return nil
        }
    }
}
