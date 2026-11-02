import Foundation

public struct MemoryFact: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    /// The user's own words that led to the fact.
    public var source: String
    public var created: Date
}

public struct MemoryJournalEntry: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var date: Date
    /// `remember`, `update`, `forget` or `undo`.
    public var operation: String
    public var factID: String
    /// The fact file before the change; nil when it did not exist. Restoring it undoes the change.
    public var before: String?
    public var after: String?
}

public enum MemoryError: Error, LocalizedError, Equatable {
    case empty, missingSource, secret, tooLong(Int), unknown(String)

    public var errorDescription: String? {
        switch self {
        case .empty: "Provide the fact to remember."
        case .missingSource: "There is no message from the user to keep as evidence. Nothing was saved."
        case .secret: "That looks like a key, token or password, so it was not saved."
        case .tooLong(let limit): "Keep the fact under \(limit) characters. Nothing was saved."
        case .unknown(let id): "No saved memory or journal entry has the id \(id)."
        }
    }
}

/// One markdown file per fact in `directory`, so the person can read, edit or delete memories by hand.
///
///     ---
///     created: 2026-11-01T12:00:00Z
///     source: "my cat is called Pixel"
///     ---
///     The user's cat is called Pixel.
///
/// Every change is journaled in `.journal` first, so `forget` and overwrites can be undone. A file that cannot be read is skipped, never deleted.
public actor MemoryStore {
    public static let maxFactCharacters = 300
    static let maxSourceCharacters = 240
    /// Only this many of the newest files are read per search, so a huge folder costs a directory listing and a bounded read.
    static let scanLimit = 300
    static let maxFileBytes = 16_384
    static let journalLimit = 200
    static let charactersPerToken = 3.5
    static let contextShare = 40.0
    static let snapshotCeiling = 4_000
    static let header = "What you remember about the user from earlier chats. When it answers the question, answer from it without a tool:"

    private let directory: URL
    private let journalDirectory: URL
    /// Journal ids sort by time, so two changes in one millisecond must still order the way they happened.
    private var lastStamp = 0
    private let now: @Sendable () -> Date

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        journalDirectory = directory.appendingPathComponent(".journal", isDirectory: true)
        self.now = now
    }

    /// The prompt characters a context window can spare for the snapshot: 1/40 of it, at most 4,000.
    public static func snapshotCharacters(contextTokens: Int) -> Int {
        min(Int(Double(max(contextTokens, 0)) / contextShare * charactersPerToken), snapshotCeiling)
    }

    /// Lowercase, single-spaced, straight quotes. Used to compare text, never to store it.
    static func fold(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "[\u{2018}\u{2019}]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "[\u{201C}\u{201D}]", with: "\"", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The cleaned fact and quote, or the reason they cannot be stored.
    public static func checked(fact: String, source: String) throws -> (fact: String, source: String) {
        let fact = fact.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let source = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !fact.isEmpty else { throw MemoryError.empty }
        guard !source.isEmpty else { throw MemoryError.missingSource }
        guard fact.count <= maxFactCharacters else { throw MemoryError.tooLong(maxFactCharacters) }
        guard !SecretGuard.looksSecret(fact), !SecretGuard.looksSecret(source) else { throw MemoryError.secret }
        return (fact, String(source.prefix(maxSourceCharacters)))
    }

    /// Saves a fact, or refreshes the one that already says the same thing. O(F log F) for F files in the folder.
    @discardableResult
    public func remember(_ fact: String, source: String) throws -> MemoryFact {
        let (text, quote) = try Self.checked(fact: fact, source: source)
        let key = Self.dedupeKey(text)
        let existing = scan().first { Self.dedupeKey($0.text) == key }
        let saved = MemoryFact(id: existing?.id ?? Self.newID(), text: text, source: quote, created: now())
        try replace(saved.id, with: Self.render(saved), operation: existing == nil ? "remember" : "update")
        return saved
    }

    @discardableResult
    public func forget(id: String) throws -> MemoryFact {
        guard let fact = fact(id: id) else { throw MemoryError.unknown(id) }
        try replace(id, with: nil, operation: "forget")
        return fact
    }

    /// Newest first.
    public func facts() -> [MemoryFact] { scan() }

    public func fact(id: String) -> MemoryFact? {
        id.isEmpty || id.contains("/") ? nil : Self.load(file(id))
    }

    /// The fact with this id, else the facts that share words with `query`, best match first and newest among equals. O(F log F + n log n).
    public func find(_ query: String) -> [MemoryFact] {
        if let exact = fact(id: query.trimmingCharacters(in: .whitespaces)) { return [exact] }
        return Self.ranked(scan(), against: query).filter { $0.score > 0 }.map(\.fact)
    }

    /// A prompt block of the facts that fit `characters`: those sharing words with `query` first, then the newest.
    /// Read once when a chat starts and kept, so the prompt prefix does not change mid-chat. Empty when nothing fits.
    public func snapshot(matching query: String, characters: Int) -> String {
        var block = Self.header
        var used = block.count
        for (fact, _) in Self.ranked(scan(), against: query) {
            let line = "\n- " + String(fact.text.prefix(Self.maxFactCharacters))
            if used + line.count <= characters { block += line; used += line.count }
        }
        return block == Self.header ? "" : block
    }

    public func journal() -> [MemoryJournalEntry] {
        files(in: journalDirectory, ext: "json").sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { try? JSONDecoder().decode(MemoryJournalEntry.self, from: Data(contentsOf: $0)) }
    }

    /// Puts the fact file back as it was before this entry. The undo is itself journaled.
    public func undo(_ entryID: String) throws {
        guard let entry = journal().first(where: { $0.id == entryID }) else { throw MemoryError.unknown(entryID) }
        try replace(entry.factID, with: entry.before, operation: "undo")
    }

    private func replace(_ id: String, with text: String?, operation: String) throws {
        let url = file(id)
        let before = try? String(contentsOf: url, encoding: .utf8)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        lastStamp = max(Int(now().timeIntervalSince1970 * 1000), lastStamp + 1)
        let entry = MemoryJournalEntry(id: "\(lastStamp)-\(Self.newID())", date: now(), operation: operation, factID: id, before: before, after: text)
        try JSONEncoder().encode(entry).write(to: journalDirectory.appendingPathComponent(entry.id + ".json"), options: .atomic)
        if let text { try Data(text.utf8).write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
        for stale in files(in: journalDirectory, ext: "json").sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(Self.journalLimit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    private func scan() -> [MemoryFact] {
        let newest = files(in: directory, ext: "md")
            .compactMap { url in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (url, $0) } }
            .sorted { $0.1 > $1.1 }.prefix(Self.scanLimit)
        return newest.compactMap { Self.load($0.0) }.sorted { $0.created != $1.created ? $0.created > $1.created : $0.id < $1.id }
    }

    private func files(in folder: URL, ext: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter { $0.pathExtension == ext }
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".md") }

    private static let stopWords: Set<String> = ["the", "and", "for", "are", "was", "you", "your", "what", "who", "how", "with", "that", "this", "have", "has", "did", "does", "can", "not", "but", "from"]

    private static func newID() -> String { String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(10)) }

    private static func dedupeKey(_ text: String) -> String { fold(text).trimmingCharacters(in: .punctuationCharacters) }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { word in
            word.count > 3 && word.hasSuffix("s") ? String(word.dropLast()) : String(word)
        }.filter { $0.count >= 3 && !stopWords.contains($0) })
    }

    /// Shared-word count first, then newest. Facts that share nothing still follow, newest first.
    private static func ranked(_ facts: [MemoryFact], against query: String) -> [(fact: MemoryFact, score: Int)] {
        let wanted = words(query)
        return facts.map { ($0, words($0.text).intersection(wanted).count) }
            .enumerated().sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }.map(\.element)
    }

    private static func render(_ fact: MemoryFact) -> String {
        let quoted = (try? String(data: JSONEncoder().encode(fact.source), encoding: .utf8)) ?? "\"\""
        return "---\ncreated: \(fact.created.formatted(.iso8601))\nsource: \(quoted)\n---\n\(fact.text)\n"
    }

    /// A file without front matter is a plain fact written by hand. Anything unreadable is nil.
    private static func load(_ url: URL) -> MemoryFact? {
        guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes, let content = String(data: data, encoding: .utf8) else { return nil }
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var created = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        var source = ""
        if lines.first == "---" {
            guard let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch line[..<colon] {
                case "created": if let date = try? Date(value, strategy: .iso8601) { created = date }
                case "source": source = (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? value
                default: break
                }
            }
            lines.removeSubrange(...end)
        }
        let text = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : MemoryFact(id: url.deletingPathExtension().lastPathComponent, text: text, source: source, created: created)
    }
}
