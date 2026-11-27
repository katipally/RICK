import CryptoKit
import Foundation
import GRDB
import RChat
import RHome

/// Image files named by the SHA-256 of their bytes, so one image is stored once however often it is attached.
public struct AttachmentStore: Sendable {
    public let directory: URL
    /// Called with the names of the files this store just deleted, so a blob copy of each can go too. Nil unless the owner of the store sets it.
    public var onRemoved: (@Sendable ([String]) -> Void)?

    public init(directory: URL) { self.directory = directory }

    /// Moves inline base64 into a file. An image that cannot be stored comes back unchanged, so none is ever lost.
    public func store(_ source: ImageSource) throws -> ImageSource {
        guard source.file == nil, !source.base64Data.isEmpty, let data = Data(base64Encoded: source.base64Data) else { return source }
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "." + Self.fileExtension(for: source.mediaType)
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do { try data.write(to: url, options: .atomic) } catch { throw DiskFull.mapped(error, saving: "this image") }
        } else {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return ImageSource(mediaType: source.mediaType, file: name, name: source.name)
    }

    /// `block` with its pictures moved into files: an image, or the pictures of a replay's tool results, which keeps a saved reply small and stores a screenshot once.
    public func stored(_ block: ContentBlock) throws -> ContentBlock {
        switch block {
        case .image(let image): .image(try store(image))
        case .replay(let replay): try replay.mappingPictures { try store($0) }.map(ContentBlock.replay) ?? block
        default: block
        }
    }

    /// Nil for inline images and for names that are not ones this store wrote.
    public func url(for source: ImageSource) -> URL? {
        guard let name = source.file, Self.isStoredName(name) else { return nil }
        return directory.appendingPathComponent(name)
    }

    public func data(for source: ImageSource) -> Data? {
        if source.file == nil { return Data(base64Encoded: source.base64Data) }
        return url(for: source).flatMap { try? Data(contentsOf: $0) }
    }

    func remove(_ names: [String]) {
        let stored = names.filter(Self.isStoredName)
        for name in stored { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        if !stored.isEmpty { onRemoved?(stored) }
    }

    /// Deletes stored files that no message, task or reference row names and that are older than `grace`, so a file written just before the
    /// message that will hold it is safe. A file still in use is never removed: a reference row, or its name inside any saved message or task,
    /// keeps it. At most `limit` files get the full text search per call, and it runs on a reader so it never holds up writes; the rest wait
    /// for a later call. The files are removed in a short write that re-checks each one's age and reference row, because saving an image
    /// touches the file before the message that names it commits. O(F) over the F files in the folder plus O(limit * saved rows).
    @discardableResult
    public func removeOrphans(from database: RickDatabase, olderThan grace: TimeInterval = 7 * 24 * 3600, limit: Int = 100, now: Date = .now) async throws -> Int {
        let cutoff = now.addingTimeInterval(-grace)
        let listed = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let old = listed.filter { Self.isStoredName($0.lastPathComponent) && Self.modified($0) < cutoff }
        guard !old.isEmpty else { return 0 }
        let unused = try await database.reader.read { db in
            var unused: [URL] = [], searched = 0
            for url in old {
                let name = url.lastPathComponent
                if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM attachment_ref WHERE file = ?)", arguments: [name]) == true { continue }
                guard searched < limit else { break }
                searched += 1
                let named = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM message WHERE instr(content_json, :name) > 0)
                        OR EXISTS (SELECT 1 FROM task_events WHERE instr(event_json, :name) > 0)
                        OR EXISTS (SELECT 1 FROM tasks WHERE instr(report, :name) > 0 OR instr(progress, :name) > 0)
                    """, arguments: ["name": name]) == true
                if !named { unused.append(url) }
            }
            return unused
        }
        guard !unused.isEmpty else { return 0 }
        let removed = try await database.writer.mappedWrite { db in
            var removed: [String] = []
            for url in unused {
                let name = url.lastPathComponent
                if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM attachment_ref WHERE file = ?)", arguments: [name]) == true { continue }
                guard Self.modified(url) < cutoff else { continue }
                do { try FileManager.default.removeItem(at: url); removed.append(name) }
                catch { RickLog.error("Could not remove unused attachment \(name): \(error.localizedDescription)") }
            }
            if !removed.isEmpty { RickLog.notice("Removed \(removed.count) unused attachment files") }
            return removed
        }
        if !removed.isEmpty { onRemoved?(removed) }
        return removed.count
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture
    }

    private static let movedMarker = "inline_images_moved"
    private static let stalledMarker = "inline_images_stalled"

    private static func isStoredName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].count == 64 && parts[0].allSatisfy(\.isHexDigit) && !parts[1].isEmpty && parts[1].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func fileExtension(for mediaType: String) -> String {
        switch mediaType.lowercased() {
        case "image/jpeg", "image/jpg": "jpg"
        case "image/png": "png"
        case "image/webp": "webp"
        case "image/gif": "gif"
        case "image/heic": "heic"
        default: "bin"
        }
    }

    /// One-time move of base64 images in saved messages into files. Safe to interrupt and to rerun: a file is written and
    /// verified before its message changes, and each message changes in one transaction. Returns how many messages moved.
    /// Once every image has moved, or two passes in a row move none because the rest cannot, it is recorded in `maintenance`, so later launches skip the scan of all messages.
    @discardableResult
    public func moveInlineImages(from database: RickDatabase) async throws -> Int {
        let ids = try await database.reader.read { db -> [String]? in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM maintenance WHERE name = ?)", arguments: [Self.movedMarker]) == true { return nil }
            return try String.fetchAll(db, sql: #"SELECT id FROM message WHERE content_json LIKE '%"base64Data":"_%'"#)
        }
        guard let ids else { return 0 }
        var moved = 0
        for id in ids {
            do { if try await moveInlineImages(in: id, database: database) { moved += 1 } }
            catch { RickLog.error("Could not move images of message \(id) out of the database: \(error.localizedDescription)") }
        }
        // No VACUUM: it holds the only writer for the whole rebuild, so the first send would wait behind it on a large
        // database. The freed pages are reused by later writes instead of returned to the disk.
        if moved > 0 { RickLog.notice("Moved images of \(moved) messages to \(directory.path)") }
        let (movedAll, stalled) = (moved == ids.count, moved == 0)
        if movedAll || stalled {
            // One pass that moves nothing may be a transient failure, so only a second such pass in a row ends the scans.
            try await database.writer.mappedWrite { db in
                let stalledBefore = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM maintenance WHERE name = ?)", arguments: [Self.stalledMarker]) == true
                if movedAll || stalledBefore { try db.execute(sql: "INSERT OR IGNORE INTO maintenance (name) VALUES (?)", arguments: [Self.movedMarker]) }
                else { try db.execute(sql: "INSERT OR IGNORE INTO maintenance (name) VALUES (?)", arguments: [Self.stalledMarker]) }
            }
        } else {
            try await database.writer.mappedWrite { try $0.execute(sql: "DELETE FROM maintenance WHERE name = ?", arguments: [Self.stalledMarker]) }
        }
        return moved
    }

    /// Stores and verifies one message's images before the write, which swaps them in only if the message is unchanged. A message that
    /// changed meanwhile stays inline and is retried on a later launch. The files are fresh, so orphan removal leaves them until referenced.
    private func moveInlineImages(in id: String, database: RickDatabase) async throws -> Bool {
        guard let json = try await database.reader.read({ try String.fetchOne($0, sql: "SELECT content_json FROM message WHERE id = ?", arguments: [id]) }) else { return false }
        var blocks = decodeContent(json)
        var files: [String] = []
        for index in blocks.indices {
            guard case .image(let source) = blocks[index], source.file == nil else { continue }
            let stored = try store(source)
            guard let file = stored.file, data(for: stored) == Data(base64Encoded: source.base64Data) else { continue }
            blocks[index] = .image(stored)
            files.append(file)
        }
        guard !files.isEmpty else { return false }
        let moved = encodeContent(blocks), attached = files
        return try await database.writer.mappedWrite { db in
            guard try String.fetchOne(db, sql: "SELECT content_json FROM message WHERE id = ?", arguments: [id]) == json else { return false }
            try db.execute(sql: "UPDATE message SET content_json = ? WHERE id = ?", arguments: [moved, id])
            for file in attached { try db.execute(sql: "INSERT OR IGNORE INTO attachment_ref (message_id, file) VALUES (?, ?)", arguments: [id, file]) }
            return true
        }
    }
}
