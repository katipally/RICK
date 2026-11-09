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
/// Each fact's embedding is cached in `.vectors`, so search finds facts by meaning as well as by shared words; a cache that is missing or stale is rebuilt, never trusted.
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
    /// How long a search may spend on embeddings before it settles for keywords.
    static let embedBudget: Duration = .milliseconds(250)
    /// A meaning match counts only at this cosine or above: NLEmbedding gives a positive cosine to nearly any pair of sentences. Untuned.
    public static let minimumSimilarity: Double = 0.35
    /// Reciprocal rank fusion damping: a hit's weight is 1 / (offset + rank), so the top few ranks count most and no score scale needs tuning.
    public static let fusionOffset = 60.0
    static let header = "What you remember about the user from earlier chats. Use an item only when it clearly answers the question; otherwise ignore it and use memory search or a tool:"

    private let directory: URL
    private let journalDirectory: URL
    private let vectors: MemoryVectors?
    private var loggedKeywordFallback = false
    /// The facts `memory search` returned, by the task that asked, oldest task first. In memory only: it tells a surface which memories shaped a reply.
    private var recalls: [(task: String, ids: [String])] = []
    static let recallTasksKept = 32
    /// Journal ids sort by time, so two changes in one millisecond must still order the way they happened.
    private var lastStamp = 0
    private let now: @Sendable () -> Date
    private var onRemoved: [@Sendable (String) async -> Void] = []
    private var onSaved: [@Sendable (String) async -> Void] = []

    /// `embedder` nil keeps search to shared words.
    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }, embedder: MemoryEmbedder? = MemoryEmbedder.system()) {
        self.directory = directory
        journalDirectory = directory.appendingPathComponent(".journal", isDirectory: true)
        vectors = embedder.map { embedder in
            MemoryVectors(directory: directory.appendingPathComponent(".vectors", isDirectory: true), embedder: embedder,
                          isAlive: { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0 + ".md").path) })
        }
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

    /// Saves a fact, or refreshes the one that already says the same thing, and embeds it. O(F log F) for F files in the folder, plus one embedding.
    @discardableResult
    public func remember(_ fact: String, source: String) async throws -> MemoryFact {
        let (text, quote) = try Self.checked(fact: fact, source: source)
        let key = Self.dedupeKey(text)
        let existing = scan().first { Self.dedupeKey($0.text) == key }
        let saved = MemoryFact(id: existing?.id ?? Self.newID(), text: text, source: quote, created: now())
        try replace(saved.id, with: Self.render(saved), operation: existing == nil ? "remember" : "update")
        if let vectors {
            vectors.prune { FileManager.default.fileExists(atPath: file($0).path) }
            _ = await MemoryVectors.within(Self.embedBudget) { vectors.vector(id: saved.id, text: saved.text) }
        }
        for run in onSaved { await run(saved.id) }
        return saved
    }

    /// Loads the embedding model and embeds every fact that has no current vector, with no time budget, off the actor at utility priority. Call it once at launch so the first search does not pay for either.
    public func warm() async {
        guard let vectors else { return }
        let facts = scan()
        await Task.detached(priority: .utility) {
            _ = vectors.embed("warm")
            for fact in facts { _ = vectors.vector(id: fact.id, text: fact.text) }
        }.value
    }

    /// Runs `run` with a fact's id once the fact is gone, forgotten or undone back to before it was saved, so what else holds its text can let go of it.
    public func whenRemoved(_ run: @escaping @Sendable (String) async -> Void) { onRemoved.append(run) }

    /// Runs `run` with a fact's id once the fact is saved, updated, or brought back by an undo, so what else holds its text can follow it.
    public func whenSaved(_ run: @escaping @Sendable (String) async -> Void) { onSaved.append(run) }

    @discardableResult
    public func forget(id: String) async throws -> MemoryFact {
        guard let fact = fact(id: id) else { throw MemoryError.unknown(id) }
        try replace(id, with: nil, operation: "forget")
        for run in onRemoved { await run(id) }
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

    /// The fact with this id, else up to `limit` facts that match `query` by shared words or by meaning, best first.
    public func search(_ query: String, limit: Int) async -> [MemoryFact] {
        if let exact = fact(id: query.trimmingCharacters(in: .whitespaces)) { return [exact] }
        let facts = scan()
        let hits = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query))
        return hits.filter { $0.score > 0 }.prefix(max(limit, 0)).map(\.fact)
    }

    /// Remembers that `task` was shown the facts with these ids, for `takeRecalled`. O(kept tasks).
    public func noteRecalled(_ ids: [String], task: String) {
        guard !ids.isEmpty else { return }
        if let index = recalls.firstIndex(where: { $0.task == task }) {
            recalls[index].ids += ids.filter { !recalls[index].ids.contains($0) }
        } else {
            recalls.append((task, ids))
            if recalls.count > Self.recallTasksKept { recalls.removeFirst() }
        }
    }

    /// The ids `memory search` returned to `task`, once: asking again gives none.
    public func takeRecalled(task: String) -> [String] {
        guard let index = recalls.firstIndex(where: { $0.task == task }) else { return [] }
        return recalls.remove(at: index).ids
    }

    /// A prompt block of the facts that match `query` by shared words or by meaning, best first, as many as fit `characters`. A fact that matches neither is never included, as in `search`.
    /// Read once when a chat starts and kept, so the prompt prefix does not change mid-chat. Empty when nothing fits.
    public func snapshot(matching query: String, characters: Int) async -> String {
        var block = Self.header
        var used = block.count
        let facts = scan()
        for (fact, _) in Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query)).filter({ $0.score > 0 }) {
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
    public func undo(_ entryID: String) async throws {
        guard let entry = journal().first(where: { $0.id == entryID }) else { throw MemoryError.unknown(entryID) }
        try replace(entry.factID, with: entry.before, operation: "undo")
        for run in entry.before == nil ? onRemoved : onSaved { await run(entry.factID) }
    }

    private func replace(_ id: String, with text: String?, operation: String) throws {
        let url = file(id)
        let before = try? String(contentsOf: url, encoding: .utf8)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        lastStamp = max(Int(now().timeIntervalSince1970 * 1000), lastStamp + 1)
        let entry = MemoryJournalEntry(id: "\(lastStamp)-\(Self.newID())", date: now(), operation: operation, factID: id, before: before, after: text)
        try JSONEncoder().encode(entry).write(to: journalDirectory.appendingPathComponent(entry.id + ".json"), options: .atomic)
        if let text { try Data(text.utf8).write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
        vectors?.remove(id)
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

    /// Cosine similarity of `query` to each fact that could be embedded within `embedBudget`; facts that could not are left out. Empty, and logged once, when there is no embedder or it did not answer.
    /// O(F * d) for F facts of d dimensions (F is at most `scanLimit`). Past about 10,000 facts, raise `scanLimit` only together with an approximate nearest neighbor index.
    private func similarities(of facts: [MemoryFact], to query: String) async -> [String: Float] {
        guard !Self.fold(query).isEmpty else { return [:] }
        let deadline = ContinuousClock.now + Self.embedBudget
        guard let vectors else { return keywordsOnly("this Mac has no sentence embedding for the language") }
        guard let asked = await MemoryVectors.within(Self.embedBudget, { vectors.embed(query) }) else { return keywordsOnly("the embedding model gave no answer in time") }
        var found: [String: Float] = [:]
        for fact in facts where ContinuousClock.now < deadline {
            if let vector = vectors.vector(id: fact.id, text: fact.text, dimension: asked.count), let score = MemoryVectors.similarity(asked, vector) { found[fact.id] = score }
        }
        return found
    }

    private func keywordsOnly(_ reason: String) -> [String: Float] {
        if !loggedKeywordFallback {
            loggedKeywordFallback = true
            RickLog.info("Memory search is using shared words only: \(reason).")
        }
        return [:]
    }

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

    /// Every fact, best match first, with its fused score (0 when nothing matched). Reciprocal rank fusion of the shared-word order and the order of facts with a similarity of at least `minimumSimilarity`; equal scores keep `facts` order, newest first.
    /// With no `similarity` this is the shared-word order. O(F log F).
    static func fused(_ facts: [MemoryFact], against query: String, similarity: [String: Float]) -> [(fact: MemoryFact, score: Double)] {
        let byWords = ranked(facts, against: query).filter { $0.score > 0 }.map(\.fact.id)
        let byMeaning = facts.enumerated().compactMap { index, fact in similarity[fact.id].map { (id: fact.id, score: $0, index: index) } }
            .filter { Double($0.score) >= minimumSimilarity }.sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }.map(\.id)
        var weight: [String: Double] = [:]
        for order in [byWords, byMeaning] {
            for (rank, id) in order.enumerated() { weight[id, default: 0] += 1 / (fusionOffset + Double(rank + 1)) }
        }
        return facts.enumerated().map { ($0.element, weight[$0.element.id] ?? 0, $0.offset) }
            .sorted { ($0.1, -$0.2) > ($1.1, -$1.2) }.map { (fact: $0.0, score: $0.1) }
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
