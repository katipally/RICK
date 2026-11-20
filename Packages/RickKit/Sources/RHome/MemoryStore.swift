import Foundation

public struct MemoryFact: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    /// The user's own words that led to the fact.
    public var source: String
    public var created: Date
    /// `chat` when the fact was saved from a conversation, by Rick on its own or on request; empty for a hand-written file.
    public var origin: String = ""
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
    case empty, missingSource, secret, tooLong(Int), unknown(String), profileLine

    public var errorDescription: String? {
        switch self {
        case .empty: "Provide the fact to remember."
        case .missingSource: "There is no message from the user to keep as evidence. Nothing was saved."
        case .secret: "That looks like a key, token or password, so it was not saved."
        case .tooLong(let limit): "Keep the fact under \(limit) characters. Nothing was saved."
        case .unknown(let id): "No saved memory or journal entry has the id \(id)."
        case .profileLine: "Write the profile line as Label: value, for example Name: Sam. Nothing was saved."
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
    static let contextShare = 40.0
    static let snapshotCeiling = 4_000
    /// The identity file: one `- Label: value` line each, read first into every snapshot and kept out of the facts.
    public static let profileID = "profile"
    static let profileLimit = 1_200
    static let recallShare = 4
    /// A meaning match counts only at this cosine or above: NLEmbedding gives a positive cosine to nearly any pair of sentences. Untuned.
    public static let minimumSimilarity: Double = 0.35
    /// Reciprocal rank fusion damping: a hit's weight is 1 / (offset + rank), so the top few ranks count most and no score scale needs tuning.
    public static let fusionOffset = 60.0
    static let header = "What you remember about the user from earlier chats. Use an item only when it clearly answers the question; otherwise ignore it and use memory search or a tool:"

    private let embedBudget: Duration
    private let directory: URL
    private let journalDirectory: URL
    private let vectors: MemoryVectors?
    private var loggedKeywordFallback = false
    private var warming: Task<Void, Never>?
    /// The parsed facts, valid while the folder's and profile's modification dates are unchanged: a turn costs two stats, not a listing and up to `scanLimit` reads. A save here updates it in place under the folder lock
    /// and keeps it only if it was valid just before; a hand edit that adds or removes a file changes the date.
    private var indexed: Index?

    /// The `scanLimit` newest files, whether or not they parse, so a save or removal can be applied without listing the folder again.
    private struct Index {
        struct Slot { let id: String; let modified: Date; let fact: MemoryFact? }
        var slots: [Slot]
        /// Whether the folder holds files beyond `slots`.
        var truncated: Bool
        var stamp: [Date?]
        var facts: [MemoryFact]

        init(slots: [Slot], truncated: Bool, stamp: [Date?]) {
            self.slots = slots
            self.truncated = truncated
            self.stamp = stamp
            facts = []
            sortFacts()
        }

        private mutating func sortFacts() {
            facts = slots.compactMap(\.fact).sorted { $0.created != $1.created ? $0.created > $1.created : $0.id < $1.id }
        }

        /// O(S log S) for S slots, at most `scanLimit`.
        mutating func put(_ slot: Slot) {
            truncated = truncated || (slots.count == MemoryStore.scanLimit && !slots.contains { $0.id == slot.id })
            slots.removeAll { $0.id == slot.id }
            slots.insert(slot, at: slots.firstIndex { $0.modified <= slot.modified } ?? slots.count)
            if slots.count > MemoryStore.scanLimit { slots.removeLast(); truncated = true }
            sortFacts()
        }

        /// False when a file beyond `slots` would take the removed one's place, so the folder has to be read again.
        mutating func remove(_ id: String) -> Bool {
            guard !truncated else { return false }
            slots.removeAll { $0.id == id }
            sortFacts()
            return true
        }
    }
    /// Unit vectors by fact id, with the text each was made from, so a turn embeds only its query. At most `scanLimit` entries; the file cache in `.vectors` backs it.
    private var vectorMemo: [String: (text: String, vector: [Float])] = [:]
    /// The facts `memory search` returned, by the task that asked, oldest task first. In memory only: it tells a surface which memories shaped a reply.
    private var recalls: [(task: String, ids: [String])] = []
    static let recallTasksKept = 32
    /// Journal ids sort by time, so two changes in one millisecond must still order the way they happened.
    private var lastStamp = 0
    private let now: @Sendable () -> Date
    private var onRemoved: [@Sendable (String) async -> Void] = []
    private var onChanged: [@Sendable (String) -> Void] = []

    /// `embedder` nil keeps search to shared words. `embedBudget` is how long a search may spend on embeddings before it settles for keywords.
    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }, embedder: MemoryEmbedder? = MemoryEmbedder.system(), embedBudget: Duration = RickLimits.Timeouts.embed) {
        self.embedBudget = embedBudget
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
        min(Int(RickLimits.Tokens.characters(tokens: Double(max(contextTokens, 0)) / contextShare)), snapshotCeiling)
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
        guard fact.fits(characters: maxFactCharacters) else { throw MemoryError.tooLong(maxFactCharacters) }
        guard !SecretGuard.looksSecret(fact), !SecretGuard.looksSecret(source) else { throw MemoryError.secret }
        return (fact, source.clipped(characters: maxSourceCharacters))
    }

    /// Saves a fact, or refreshes the one that already says the same thing (same words in order, ignoring case, punctuation and filler; a near match by meaning is not merged, since the embedding cutoff is untuned), and embeds it. O(S log S) for the S at most `scanLimit` indexed facts while the index is valid, else O(F log F) for F files in the folder; plus one embedding.
    /// An origin that is an agent's namespace keeps the fact private to that agent, and only a fact in the same namespace is refreshed, so an agent never overwrites another's or the shared memory.
    @discardableResult
    public func remember(_ fact: String, source: String, origin: String = "") async throws -> MemoryFact {
        let (text, quote) = try Self.checked(fact: fact, source: source)
        let key = Self.dedupeKey(text)
        let existing = scan().first { Self.dedupeKey($0.text) == key && Self.namespace(of: $0.origin) == Self.namespace(of: origin) }
        let saved = MemoryFact(id: existing?.id ?? Self.newID(), text: text, source: quote, created: now(), origin: origin)
        try await write(saved, operation: existing == nil ? "remember" : "update")
        return saved
    }

    /// Rewrites a fact's text in place, keeping its id, source, date and origin. An agent (`namespace` set) revises only its own facts, never the shared memory or another agent's.
    @discardableResult
    public func revise(id: String, text: String, namespace: String? = nil) async throws -> MemoryFact {
        guard let old = fact(id: id), namespace == nil || old.origin == namespace else { throw MemoryError.unknown(id) }
        let (checked, _) = try Self.checked(fact: text, source: old.source.isEmpty ? text : old.source)
        var saved = old
        saved.text = checked
        try await write(saved, operation: "update")
        return saved
    }

    private func write(_ saved: MemoryFact, operation: String) async throws {
        try replace(saved.id, with: Self.render(saved), operation: operation)
        if let vectors {
            vectors.prune { FileManager.default.fileExists(atPath: file($0).path) }
            _ = await MemoryVectors.within(embedBudget) { vectors.vector(id: saved.id, text: saved.text) }
        }
    }

    /// The profile's `Label: value` lines, in file order.
    public func profileLines() -> [String] {
        ((try? String(contentsOf: file(Self.profileID), encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
    }

    /// Sets one profile line, `Label: value`, replacing the line with the same label; an empty value removes it. Journaled like a fact, under the id `profile`.
    public func updateProfile(_ line: String) async throws {
        let entry = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let colon = entry.firstIndex(of: ":"), colon != entry.startIndex else { throw MemoryError.profileLine }
        let label = entry[..<colon].trimmingCharacters(in: .whitespaces), value = entry[entry.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !SecretGuard.looksSecret(entry) else { throw MemoryError.secret }
        guard entry.count <= Self.maxFactCharacters else { throw MemoryError.tooLong(Self.maxFactCharacters) }
        let folded = Self.fold(label)
        var lines = profileLines().filter { Self.fold(String($0.prefix { $0 != ":" })) != folded }
        if !value.isEmpty { lines.append("\(label): \(value)") }
        let body = "# About the user\n" + lines.map { "- " + $0 + "\n" }.joined()
        guard body.count <= Self.profileLimit else { throw MemoryError.tooLong(Self.profileLimit) }
        try replace(Self.profileID, with: body, operation: "update")
    }

    /// Facts Rick saved on its own since `date`, newest first. Without a `namespace`, an agent's private facts are left out.
    public func learned(since date: Date, namespace: String? = nil) -> [MemoryFact] { visible(to: namespace).filter { !$0.origin.isEmpty && $0.created >= date } }

    /// Undoes the newest saved change to this fact: the fact it created goes, or the text it replaced comes back.
    public func undoChange(to id: String) async throws {
        guard let entry = journal().first(where: { $0.factID == id && $0.operation != "undo" }) else { throw MemoryError.unknown(id) }
        try await undo(entry.id)
    }

    /// Loads the embedding model and embeds every fact that has no current vector, with no time budget, off the actor at utility priority, so the first search does not pay for either.
    /// With no facts there is nothing to search, so the model stays unloaded until the first save or the first search over a fact. It runs once: a later call waits for that run, or returns at once when it is done, so callers may ask at every sign that a turn is coming.
    public func warm() async {
        guard let vectors else { return }
        if let warming { return await warming.value }
        let facts = scan()
        guard !facts.isEmpty else { return }
        let span = Perf.begin(.memoryWarm)
        let task = Task.detached(priority: .utility) {
            _ = vectors.embed("warm")
            for fact in facts { _ = vectors.vector(id: fact.id, text: fact.text) }
        }
        warming = task
        await task.value
        Perf.end(span, "facts=\(facts.count)")
    }

    /// Runs `run` with a fact's id once the fact is gone, forgotten or undone back to before it was saved, so what else holds its text can let go of it.
    public func whenRemoved(_ run: @escaping @Sendable (String) async -> Void) { onRemoved.append(run) }

    /// Runs `run` with a fact's id after any change to it: saved, rewritten, forgotten or undone. `fact(id:)` says whether it still exists.
    public func whenChanged(_ run: @escaping @Sendable (String) -> Void) { onChanged.append(run) }

    @discardableResult
    public func forget(id: String) async throws -> MemoryFact {
        guard let fact = fact(id: id) else { throw MemoryError.unknown(id) }
        try replace(id, with: nil, operation: "forget")
        for run in onRemoved { await run(id) }
        return fact
    }

    /// Newest first.
    public func facts() -> [MemoryFact] { scan() }

    /// What a namespace can see, newest first: the shared facts and, for an agent, its own.
    public func list(namespace: String? = nil) -> [MemoryFact] { visible(to: namespace) }

    public func fact(id: String) -> MemoryFact? {
        id.isEmpty || id.contains("/") || id == Self.profileID ? nil : Self.load(file(id))
    }

    /// The fact with this id, else the facts that share words with `query`, best match first and newest among equals. O(F log F + n log n).
    public func find(_ query: String) -> [MemoryFact] {
        if let exact = fact(id: query.trimmingCharacters(in: .whitespaces)) { return [exact] }
        return Self.ranked(scan(), against: query).filter { $0.score > 0 }.map(\.fact)
    }

    /// The facts one reader may see: the shared memory and its own namespace. A nil namespace is the shared memory alone, so no agent's facts reach a chat or another agent. O(F).
    private func visible(to namespace: String?) -> [MemoryFact] {
        scan().filter { Self.namespace(of: $0.origin) == nil || Self.namespace(of: $0.origin) == namespace }
    }

    private static func namespace(of origin: String) -> String? { origin.hasPrefix("agent:") ? origin : nil }

    /// The fact with this id, else up to `limit` facts that match `query` by shared words or by meaning, best first. `namespace` is the agent asking, if any.
    public func search(_ query: String, limit: Int, namespace: String? = nil) async -> [MemoryFact] {
        if let exact = fact(id: query.trimmingCharacters(in: .whitespaces)), Self.namespace(of: exact.origin).map({ $0 == namespace }) ?? true { return [exact] }
        let facts = visible(to: namespace)
        let hits = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query))
        return hits.filter { $0.score > 0 }.prefix(max(limit, 0)).map(\.fact)
    }

    /// The facts a request to forget `query` could mean: the one with that id, else the best match, or all the matches that tie for the most shared words when the words do not tell them apart. O(F log F).
    public func forgetCandidates(_ query: String, namespace: String? = nil) async -> [MemoryFact] {
        let found = await search(query, limit: 5, namespace: namespace)
        guard found.count > 1 else { return found }
        let wanted = Self.words(query)
        let shared = found.map { Self.words($0.text).intersection(wanted).count }
        return zip(found, shared).filter { $0.1 == shared.max() }.map(\.0)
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
    public func snapshot(matching query: String, characters: Int, namespace: String? = nil) async -> String {
        var block = Self.header
        var used = block.count
        let facts = visible(to: namespace)
        let matched = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query)).filter { $0.score > 0 }
        let lines = profileLines().map { "\n[profile] " + $0 } + matched.map { "\n- " + String($0.fact.text.prefix(Self.maxFactCharacters)) }
        for line in lines where used + line.count <= characters { block += line; used += line.count }
        return block == Self.header ? "" : block
    }

    /// The prompt characters one message's extra memory may use: a quarter of the snapshot's share.
    public static func recallCharacters(contextTokens: Int) -> Int { snapshotCharacters(contextTokens: contextTokens) / recallShare }

    /// Facts for one message, as many as fit `characters` and at most `limit`: the best matches for `query`, then facts saved since `since`, leaving out those the `shown` snapshot already lists. O(F log F).
    public func recall(matching query: String, shown: String, since: Date, characters: Int, limit: Int = 6, namespace: String? = nil) async -> [MemoryFact] {
        Self.recalled(from: await recallCandidates(matching: query, since: since, namespace: namespace), shown: shown, characters: characters, limit: limit)
    }

    /// What `recall` chooses from, in its order: the matches for `query`, best first, then the facts saved since `since`. It does not depend on what `shown` lists, so it can be read while the snapshot is.
    public func recallCandidates(matching query: String, since: Date, namespace: String? = nil) async -> [MemoryFact] {
        let facts = visible(to: namespace)
        let matched = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query)).filter { $0.score > 0 }.map(\.fact)
        return matched + facts.filter { $0.created >= since }
    }

    /// The first `limit` of `candidates` that `shown` does not list, once each, whose lines fit `characters`. O(candidates).
    public static func recalled(from candidates: [MemoryFact], shown: String, characters: Int, limit: Int = 6) -> [MemoryFact] {
        var used = 0, seen = Set<String>(), kept: [MemoryFact] = []
        for fact in candidates where kept.count < limit {
            let line = String(fact.text.prefix(Self.maxFactCharacters))
            guard !shown.contains("- " + line), seen.insert(fact.id).inserted, used + line.count + 3 <= characters else { continue }
            kept.append(fact)
            used += line.count + 3
        }
        return kept
    }

    /// The newest journal entry for this fact. Reads files newest first and stops at the match, not all `journalLimit`.
    public func lastChange(of factID: String) -> MemoryJournalEntry? {
        files(in: journalDirectory, ext: "json").sorted { $0.lastPathComponent > $1.lastPathComponent }.lazy
            .compactMap { try? JSONDecoder().decode(MemoryJournalEntry.self, from: Data(contentsOf: $0)) }.first { $0.factID == factID }
    }

    public func journal() -> [MemoryJournalEntry] {
        files(in: journalDirectory, ext: "json").sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { try? JSONDecoder().decode(MemoryJournalEntry.self, from: Data(contentsOf: $0)) }
    }

    /// Puts the fact file back as it was before this entry. The undo is itself journaled.
    public func undo(_ entryID: String) async throws {
        guard let entry = journal().first(where: { $0.id == entryID }) else { throw MemoryError.unknown(entryID) }
        try replace(entry.factID, with: entry.before, operation: "undo")
        if entry.before == nil { for run in onRemoved { await run(entry.factID) } }
    }

    private func replace(_ id: String, with text: String?, operation: String) throws {
        let url = file(id)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        try locked { held in
            let before = try? String(contentsOf: url, encoding: .utf8)
            let valid = held && indexed?.stamp == Self.stamp(of: directory, profile: file(Self.profileID))
            lastStamp = max(Int(now().timeIntervalSince1970 * 1000), lastStamp + 1)
            let entry = MemoryJournalEntry(id: "\(lastStamp)-\(Self.newID())", date: now(), operation: operation, factID: id, before: before, after: text)
            do {
                try JSONEncoder().encode(entry).write(to: journalDirectory.appendingPathComponent(entry.id + ".json"), options: .atomic)
                if let text { try Data(text.utf8).write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
            } catch { indexed = nil; throw DiskFull.mapped(error, saving: "this memory") }
            guard valid, var index = indexed else { indexed = nil; return }
            let kept: Bool
            if id == Self.profileID { kept = true }
            else if text == nil { kept = index.remove(id) }
            else if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate { index.put(.init(id: id, modified: modified, fact: Self.load(url))); kept = true }
            else { kept = false }
            index.stamp = Self.stamp(of: directory, profile: file(Self.profileID))
            indexed = kept ? index : nil
        }
        vectors?.remove(id)
        vectorMemo[id] = nil
        for run in onChanged { run(id) }
        for stale in files(in: journalDirectory, ext: "json").sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(Self.journalLimit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    /// Drops the cached index so the next read rescans the folder. Call when a surface opens, so an edit in place is seen.
    public func refresh() { indexed = nil }

    /// Read with `attributesOfItem`: a URL caches its resource values, so a long-lived URL would report a change made by another store as the old date.
    private static func stamp(of directory: URL, profile: URL) -> [Date?] {
        [directory, profile].map { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
    }

    /// O(1) while the index is valid; otherwise O(F log F) for F files.
    private func scan() -> [MemoryFact] {
        let stamp = Self.stamp(of: directory, profile: file(Self.profileID))
        if let indexed, indexed.stamp == stamp { return indexed.facts }
        let found = rescan(stamp)
        indexed = found
        return found.facts
    }

    private func rescan(_ stamp: [Date?]) -> Index {
        let all = files(in: directory, ext: "md").filter { $0.deletingPathExtension().lastPathComponent != Self.profileID }
            .compactMap { url in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (url, $0) } }
            .sorted { $0.1 > $1.1 }
        let slots = all.prefix(Self.scanLimit).map { Index.Slot(id: $0.0.deletingPathExtension().lastPathComponent, modified: $0.1, fact: Self.load($0.0)) }
        return Index(slots: slots, truncated: all.count > Self.scanLimit, stamp: stamp)
    }

    /// Holds an advisory `flock` on a `.lock` file in the folder, so a second store or the CLI saving here cannot land between this store's write and the stamp it records for its index.
    /// `held` is false when the lock could not be taken in about a second; the save goes ahead without it and the index is dropped.
    private func locked(_ body: (_ held: Bool) throws -> Void) throws {
        let fd = open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return try body(false) }
        defer { close(fd) }
        let deadline = ContinuousClock.now + .seconds(1)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { return try body(false) }
            usleep(1_000)
        }
        try body(true)
    }

    private func files(in folder: URL, ext: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter { $0.pathExtension == ext }
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".md") }

    /// Cosine similarity of `query` to each fact that could be embedded within `embedBudget`; facts that could not are left out. Empty, and logged once, when there is no embedder or it did not answer.
    /// O(F * d) for F facts of d dimensions (F is at most `scanLimit`), with no file reads or embeddings once the facts are in `vectorMemo`. Past about 10,000 facts, raise `scanLimit` only together with an approximate nearest neighbor index.
    private func similarities(of facts: [MemoryFact], to query: String) async -> [String: Float] {
        guard !facts.isEmpty, !Self.fold(query).isEmpty else { return [:] }
        let span = Perf.begin(.memorySearch)
        defer { Perf.end(span, "facts=\(facts.count)") }
        let deadline = ContinuousClock.now + embedBudget
        guard let vectors else { return keywordsOnly("this Mac has no sentence embedding for the language") }
        guard let asked = await MemoryVectors.within(embedBudget, { vectors.embed(query) }) else { return keywordsOnly("the embedding model gave no answer in time") }
        var found: [String: Float] = [:]
        if vectorMemo.count > Self.scanLimit { vectorMemo.removeAll() }
        for fact in facts where ContinuousClock.now < deadline {
            let vector: [Float]
            if let memo = vectorMemo[fact.id], memo.text == fact.text, memo.vector.count == asked.count { vector = memo.vector }
            else if let made = vectors.vector(id: fact.id, text: fact.text, dimension: asked.count) { vector = made; vectorMemo[fact.id] = (fact.text, made) }
            else { continue }
            if let score = MemoryVectors.similarity(asked, vector) { found[fact.id] = score }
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

    /// Left out of a dedupe key: filler and the subject every fact shares, so "The user's favorite number is 42." and "Favorite number: 42" are one fact. The measured miss was the same fact worded twice.
    private static let dedupeFiller: Set<Substring> = ["the", "a", "an", "is", "are", "was", "user", "users", "s"]

    /// Words and numbers in order, without the filler; the folded text when nothing else is left. O(length).
    private static func dedupeKey(_ text: String) -> String {
        let folded = fold(text)
        let key = folded.split { !$0.isLetter && !$0.isNumber }.filter { !dedupeFiller.contains($0) }.joined(separator: " ")
        return key.isEmpty ? folded : key
    }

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
        let origin = fact.origin.isEmpty ? "" : "origin: \(fact.origin)\n"
        return "---\ncreated: \(fact.created.formatted(.iso8601))\nsource: \(quoted)\n\(origin)---\n\(fact.text)\n"
    }

    /// A file without front matter is a plain fact written by hand. Anything unreadable is nil.
    private static func load(_ url: URL) -> MemoryFact? {
        guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes, let content = String(data: data, encoding: .utf8) else { return nil }
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var created = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        var source = "", origin = ""
        if lines.first == "---" {
            guard let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch line[..<colon] {
                case "created": if let date = try? Date(value, strategy: .iso8601) { created = date }
                case "source": source = (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? value
                case "origin": origin = value
                default: break
                }
            }
            lines.removeSubrange(...end)
        }
        let text = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : MemoryFact(id: url.deletingPathExtension().lastPathComponent, text: text, source: source, created: created, origin: origin)
    }
}
