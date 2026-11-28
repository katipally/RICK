import Foundation

/// The hand-off from the share extension to the app: one folder per share in the App Group container. The extension writes the files, then the manifest last; the app reads a folder only once its manifest exists, and removes it after the item is in the chat.
enum ShareInbox {
    static let group = "group.com.katipally.rick"
    /// The most attachments a message carries, as in the composer.
    static let maxFiles = 10
    /// A share the extension never finished, which no manifest will claim.
    private static let abandonedAfter: TimeInterval = 86_400
    private static let manifest = "manifest.json"
    private static let macNameKey = "macName"

    enum Destination: String, Codable, Sendable { case chat, mac }

    struct File: Codable, Hashable, Sendable {
        enum Kind: String, Codable, Sendable { case image, file }
        var kind: Kind
        var name: String
        /// Relative to the share's folder. Each file sits in its own subfolder, so two files with one name never collide and the name stays the original.
        var path: String

        func url(in folder: URL) -> URL { folder.appendingPathComponent(path) }
    }

    struct Entry: Codable, Identifiable, Sendable {
        var id: String
        var createdAt: Date
        var destination: Destination
        /// What the person typed in "Ask Rick about this".
        var note: String
        /// Shared text and links, one per paragraph.
        var shared: String
        var files: [File]
    }

    /// Nil when the App Group is not provisioned for this build.
    private static var root: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("ShareInbox", isDirectory: true)
    }

    private static var defaults: UserDefaults? { UserDefaults(suiteName: group) }

    /// The Mac the app knows, written by the app so the extension can offer "Hand to Mac" only when there is one.
    static var macName: String? {
        get { defaults?.string(forKey: macNameKey) }
        set { defaults?.set(newValue, forKey: macNameKey) }
    }

    static func folder(of id: String) -> URL? { root?.appendingPathComponent(id, isDirectory: true) }

    static func stage() throws -> (id: String, folder: URL) {
        let id = UUID().uuidString
        guard let folder = folder(of: id) else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (id, folder)
    }

    /// Copies a file (a stream, never read into memory) into its own subfolder of `folder`. Synchronous file work.
    static func add(_ source: URL, kind: File.Kind, to folder: URL) throws -> File {
        let sub = UUID().uuidString
        let name = source.lastPathComponent
        let target = folder.appendingPathComponent(sub, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target.appendingPathComponent(name))
        return File(kind: kind, name: name, path: sub + "/" + name)
    }

    static func commit(_ entry: Entry, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entry).write(to: folder.appendingPathComponent(manifest), options: .atomic)
    }

    static func discard(id: String) {
        if let folder = folder(of: id) { try? FileManager.default.removeItem(at: folder) }
    }

    static func url(of file: File, in entry: Entry) -> URL? { folder(of: entry.id).map(file.url(in:)) }

    /// Finished shares, oldest first. Folders without a manifest are left to finish unless they are older than a day.
    static func pending() -> [Entry] {
        guard let root, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var found: [Entry] = []
        for name in names {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            if let data = try? Data(contentsOf: folder.appendingPathComponent(manifest)), let entry = try? decoder.decode(Entry.self, from: data) {
                found.append(entry)
            } else if let made = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate, Date.now.timeIntervalSince(made) > abandonedAfter {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        return found.sorted { $0.createdAt < $1.createdAt }
    }
}
