import CryptoKit
import Foundation

/// Who wrote a fact and from where. Kept in front matter as `via`, `message`, `surface`; a file without `via` has no writer (hand-written, or saved before provenance).
public struct MemoryWriter: Sendable, Equatable {
    public enum Path: String, Sendable, CaseIterable { case tool, reflect, retrospective, settings, style }
    public var path: Path
    /// The chat message the fact came from, when there is one.
    public var messageID: String?
    /// `notch`, `voice`, `phone`, `cli`, `task`, `watch` or `mcp`.
    public var surface: String?

    public init(path: Path, messageID: String? = nil, surface: String? = nil) {
        self.path = path; self.messageID = messageID; self.surface = surface
    }

    /// The message and surface of the turn running this code. Set by `TurnRunner.run` around every turn; `path` is ignored.
    @TaskLocal public static var current: MemoryWriter?

    /// `path` with `current`'s message and surface.
    public static func turn(_ path: Path) -> MemoryWriter { MemoryWriter(path: path, messageID: current?.messageID, surface: current?.surface) }
}

public struct MemoryFact: Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    /// The user's own words that led to the fact.
    public var source: String
    public var created: Date
    /// `chat` when the fact was saved from a conversation, by Rick on its own or on request; empty for a hand-written file.
    public var origin: String = ""
    public var kind: MemoryKind = .fact
    /// A file without the key counts as confirmed, so a hand-written fact is never archived by maintenance.
    public var status: MemoryStatus = .confirmed
    /// The person keeps it in mind whatever its status, ahead of every other fact. Key `pinned: true`.
    public var pinned = false
    /// `YYYY-MM-DD`: when an event or plan happens, and the last day the fact holds.
    public var on: String?
    public var until: String?
    /// When the person last said or confirmed it; the creation date until then.
    public var seen: Date?
    public var confirmations = 1
    /// The id of the fact this one replaced.
    public var supersedes: String?
    /// Set only on a fact read from the archive.
    public var archive: Archive?
    public var writer: MemoryWriter? = nil
    /// Lessons only: Rick's words or end state the lesson corrects, at most `MemoryStore.maxSourceCharacters`. Key `did`, JSON-quoted like `source`.
    public var did: String? = nil
    /// When Rick last wrote the file. Key `written`. Nil on files from before this change.
    public var written: Date? = nil
    /// Set by `load`: the file's modification date is more than 2 s after `written`, so someone edited it outside Rick.
    public var handEdited = false

    /// Never changed by a background pass, only proposed: written by hand, edited outside Rick, edited in Settings, or pinned.
    public var isProtected: Bool { origin.isEmpty || handEdited || writer?.path == .settings || pinned }

    /// The badge the Memory screen shows: the person wrote it (in Settings, by hand or in the file), it came from a tool call no message of theirs backs, or Rick learned it.
    public var provenance: MemorySource {
        if handEdited || writer?.path == .settings || (writer == nil && origin.isEmpty) { return .you }
        return writer?.path == .tool && writer?.messageID == nil ? .outside : .learned
    }

    /// `labeled` plus age and confirmations, for per-message recall only:
    /// "<labeled> [saved YYYY-MM-DD(, last said YYYY-MM-DD when > 30 days after saved)(, said N times when N > 1)(, inferred when tentative)]". Pure function of the fact.
    public var recallLine: String {
        var notes = ["saved " + MemoryStore.day(created)]
        if let seen, seen > created.addingTimeInterval(30 * 86_400) { notes.append("last said " + MemoryStore.day(seen)) }
        if confirmations > 1 { notes.append("said \(confirmations) times") }
        if status == .tentative { notes.append("inferred") }
        return labeled + " [" + notes.joined(separator: ", ") + "]"
    }

    public struct Archive: Sendable, Equatable {
        public var date: Date
        public var reason: MemoryArchiveReason
        /// The id of the fact that replaced this one, or who archived it (`lint`, `reflect`, `user`).
        public var by: String
    }

    public var lastSeen: Date { seen ?? created }

    /// Whether the fact stopped holding before `today` (`YYYY-MM-DD`).
    public func isExpired(on today: String) -> Bool { until.map { $0 < today } ?? false }

    /// The text as a prompt line carries it, with its dates.
    public var labeled: String {
        let dates = [on.map { "on \($0)" }, until.map { "until \($0)" }].compactMap { $0 }
        return String(text.prefix(MemoryStore.maxFactCharacters)) + (dates.isEmpty ? "" : " (" + dates.joined(separator: " ") + ")")
    }
}

public enum MemoryKind: String, Sendable, CaseIterable { case fact, preference, plan, event, possession }

/// Ordered by how sure Rick is: `confirmed` by the person (said outright, or a Yes), `learned` from what they wrote, `tentative` guessed.
public enum MemoryStatus: String, Sendable, CaseIterable, Comparable {
    case tentative, learned, confirmed

    public static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

    /// The front matter value, older spellings included: `observed` is learned, `stated` confirmed. A file keeps the old word until it is next written.
    init?(file value: String) {
        switch value {
        case "observed": self = .learned
        case "stated": self = .confirmed
        default: self.init(rawValue: value)
        }
    }
}

public enum MemorySource: String, Sendable { case you, learned, outside }

/// What is always in mind: the person's own words (`aboutYou`, the profile lines, and `howRickWorks`, the custom instructions), then the confirmed and pinned facts that fit `limit`, best first.
public struct MemoryCore: Sendable, Equatable {
    public var aboutYou: String
    public var howRickWorks: String
    /// In mind, ranked.
    public var facts: [MemoryFact]
    /// Confirmed or pinned, but past `limit`.
    public var movedOut: [MemoryFact]
    public var used: Int
    public var limit: Int
    /// The person's last pin, confirm, forget or edit in this run, after which a conversation takes its memory note again.
    public var ownerEdited: Date?

    public init(aboutYou: String = "", howRickWorks: String = "", facts: [MemoryFact] = [], movedOut: [MemoryFact] = [], used: Int = 0, limit: Int = 0, ownerEdited: Date? = nil) {
        (self.aboutYou, self.howRickWorks, self.facts, self.movedOut, self.used, self.limit, self.ownerEdited) = (aboutYou, howRickWorks, facts, movedOut, used, limit, ownerEdited)
    }
}

public enum MemoryArchiveReason: String, Sendable, CaseIterable { case superseded, merged, duplicate, expired, stale, contradicted, manual }

public struct MemoryJournalEntry: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var date: Date
    /// `remember`, `update`, `pin`, `forget`, `archive`, `restore`, `undo`, or `move_out` (the fact no longer fits what is always in mind; its file is unchanged).
    public var operation: String
    public var factID: String
    /// The fact file before the change; nil when it did not exist. Restoring it undoes the change.
    public var before: String?
    public var after: String?
    /// The fact's file in the archive before an `archive`, `restore` or the `undo` of one; nil when it had none.
    public var archived: String?
    /// The learning pass that made this change, or nil. Synthesized Decodable reads a missing key as nil, so old entries load.
    public var group: String? = nil
    /// Whether the file in `before` read as edited outside Rick, so an undo keeps that protection and no more. Nil on old entries, read as not edited.
    public var beforeHandEdited: Bool? = nil

    /// Set by a learning pass around its writes; `replace` stamps it on every entry it writes.
    @TaskLocal public static var currentGroup: String?
}

/// How a lesson has been used. Kept in `<store>/.usage.json`, never journaled, so counting does not push real changes out of the 200-entry journal.
public struct MemoryUsage: Codable, Sendable, Equatable {
    public var injected = 0
    public var lastInjected: Date?
    public var misses = 0
    /// When counting began for this lesson; nil for an entry made by a count, which counts from the lesson's creation.
    public var since: Date?
    public init(injected: Int = 0, lastInjected: Date? = nil, misses: Int = 0, since: Date? = nil) { self.injected = injected; self.lastInjected = lastInjected; self.misses = misses; self.since = since }
}

public enum MemoryError: Error, LocalizedError, Equatable {
    case empty, missingSource, secret, tooLong(Int), unknown(String), profileLine, date(String), forgotten

    public var errorDescription: String? {
        switch self {
        case .empty: "Provide the fact to remember."
        case .forgotten: "The user asked Rick to forget this, so it is not learned again. Nothing was saved."
        case .missingSource: "There is no message from the user to keep as evidence. Nothing was saved."
        case .secret: "That looks like a key, token or password, so it was not saved."
        case .tooLong(let limit): "Keep the fact under \(limit) characters. Nothing was saved."
        case .unknown(let id): "No saved memory or journal entry has the id \(id)."
        case .profileLine: "Write the profile line as Label: value, for example Name: Sam. Nothing was saved."
        case .date(let value): "Write the date as YYYY-MM-DD, for example 2026-11-02, not \(value). Nothing was saved."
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
/// Optional keys: `origin`, `kind`, `status`, `pinned`, `on`, `until`, `seen`, `confirmations`, `supersedes`, `via`, `message`, `surface`, `did`, `written`. A file without them takes the defaults, and an unknown key is ignored.
/// A fact that stopped holding or was replaced moves to `archive/`, with `archived`, `reason` and `by` added, and `restore` brings it back.
/// A forgotten fact leaves a tombstone: front matter `forgotten`, `forgotten_by`, `forgotten_reason` and no text, which every read skips and sync carries like any file,
/// so a file that is simply missing on one device never reads as a forget on another. `lint` removes tombstones after `MemoryLint.tombstoneDays`.
/// Every change is journaled in `.journal` first, so `forget`, `archive` and overwrites can be undone. A file that cannot be read is skipped, never deleted.
/// Each fact's embedding is cached in `.vectors`, so search finds facts by meaning as well as by shared words; a cache that is missing or stale is rebuilt, never trusted.
public actor MemoryStore {
    public static let maxFactCharacters = 300
    static let maxSourceCharacters = 240
    /// Only this many of the newest files are indexed; past it a file stays on disk but out of search. 10,000 matches the point `similarities` names for an approximate index.
    public static let scanLimit = 10_000
    static let maxFileBytes = 16_384
    public static let journalLimit = 200
    /// The identity file: one `- Label: value` line each, read first into every snapshot and kept out of the facts.
    public static let profileID = "profile"
    public static let profileLimit = 2_000
    /// What is always in mind, the person's words and the facts together, at most; and the facts' share of it.
    public static let alwaysOnCeiling = 10_000, factsCeiling = 6_000
    /// The share of a model's window that is always in mind, and that one message's recall may add.
    static let alwaysOnShare = 0.06, messageShare = 0.03
    static let recallCeiling = 2_400
    /// About this many facts fit a message's recall at the largest window.
    public static let recallFacts = 10
    static let archiveFolder = "archive"
    /// A meaning match counts only at this cosine or above: NLEmbedding gives a positive cosine to nearly any pair of sentences. Untuned.
    public static let minimumSimilarity: Double = 0.35
    /// Reciprocal rank fusion damping: a hit's weight is 1 / (offset + rank), so the top few ranks count most and no score scale needs tuning.
    public static let fusionOffset = 60.0
    /// Relationships and the people in them, which rank in mind right after what the person pinned.
    private static let peopleShape = NSRegularExpression.constant(#"(?i)\b(?:wife|husband|partner|spouse|fianc[ée]e?|girlfriend|boyfriend|son|daughter|kids?|child(?:ren)?|baby|mom|mum|mother|dad|father|parents?|sister|brother|sibling|grand(?:ma|pa|mother|father|son|daughter)|aunt|uncle|cousin|niece|nephew|friend|boss|manager|colleague|coworker|roommate|neighbou?r)s?\b"#)

    private let embedBudget: Duration
    private let directory: URL
    private let journalDirectory: URL
    private let archiveDirectory: URL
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
        /// Term counts over `facts`, updated by `put` and `remove` so a search never rebuilds them.
        var lexicon = Lexicon()

        init(slots: [Slot], truncated: Bool, stamp: [Date?]) {
            self.slots = slots
            self.truncated = truncated
            self.stamp = stamp
            facts = []
            sortFacts()
            lexicon = Lexicon(facts)
        }

        private mutating func sortFacts() {
            facts = slots.compactMap(\.fact).sorted { $0.created != $1.created ? $0.created > $1.created : $0.id < $1.id }
        }

        /// O(S log S) for S slots, at most `scanLimit`.
        mutating func put(_ slot: Slot) {
            truncated = truncated || (slots.count == MemoryStore.scanLimit && !slots.contains { $0.id == slot.id })
            slots.removeAll { $0.id == slot.id }
            slots.insert(slot, at: slots.firstIndex { $0.modified <= slot.modified } ?? slots.count)
            if let fact = slot.fact { lexicon.put(fact) } else { lexicon.remove(slot.id) }
            if slots.count > MemoryStore.scanLimit { lexicon.remove(slots.removeLast().id); truncated = true }
            sortFacts()
        }

        /// False when a file beyond `slots` would take the removed one's place, so the folder has to be read again.
        mutating func remove(_ id: String) -> Bool {
            guard !truncated else { return false }
            slots.removeAll { $0.id == id }
            lexicon.remove(id)
            sortFacts()
            return true
        }
    }
    /// Unit vectors by fact id, with the text each was made from, so a turn embeds only its query. At most `scanLimit` entries; the file cache in `.vectors` backs it.
    private var vectorMemo: [String: (text: String, vector: [Float])] = [:]
    /// The facts `memory search` returned, by the task that asked, oldest task first. In memory only: it tells a surface which memories shaped a reply.
    private var recalls: [(task: String, ids: [String])] = []
    static let recallTasksKept = 32
    /// The lesson ids each conversation was last shown, oldest first, at most `recallTasksKept`. In memory only, for `noteCorrected`.
    private var lastShown: [(conversation: String, ids: [String])] = []
    /// Journal ids sort by time, so two changes in one millisecond must still order the way they happened.
    private var lastStamp = 0
    private let now: @Sendable () -> Date
    private var onRemoved: [@Sendable (String) async -> Void] = []
    private var onChanged: [@Sendable (String) -> Void] = []
    /// See `MemoryCore.ownerEdited`. In memory only: after a relaunch a conversation's note is kept and the change rides its update lines.
    private var ownerEdited: Date?
    /// The ids journaled as moved out of mind, read once from `.moved-out.json`, so each move is journaled once.
    private var movedOutJournaled: Set<String>?

    /// `embedder` nil keeps search to shared words. `embedBudget` is how long a search may spend on embeddings before it settles for keywords.
    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }, embedder: MemoryEmbedder? = MemoryEmbedder.system(), embedBudget: Duration = RickLimits.Timeouts.embed) {
        self.embedBudget = embedBudget
        self.directory = directory
        journalDirectory = directory.appendingPathComponent(".journal", isDirectory: true)
        archiveDirectory = directory.appendingPathComponent(Self.archiveFolder, isDirectory: true)
        vectors = embedder.map { embedder in
            MemoryVectors(directory: directory.appendingPathComponent(".vectors", isDirectory: true), embedder: embedder,
                          isAlive: { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0 + ".md").path) })
        }
        self.now = now
    }

    /// What is always in mind for a model with this window: 6% of it in characters, at most `alwaysOnCeiling`.
    public static func alwaysOnLimit(windowTokens: Int) -> Int {
        min(Int(RickLimits.Tokens.characters(tokens: Double(max(windowTokens, 0)) * alwaysOnShare)), alwaysOnCeiling)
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
        guard !SecretGuard.looksSecret(MemorySuggestions.plain(fact)), !SecretGuard.looksSecret(MemorySuggestions.plain(source)) else { throw MemoryError.secret }
        return (fact, source.clipped(characters: maxSourceCharacters))
    }

    /// Saves a fact, or refreshes the one that already says the same thing (same words in order, ignoring case, punctuation and filler; a near match by meaning is not merged, since the embedding cutoff is untuned), and embeds it. O(S log S) for the S at most `scanLimit` indexed facts while the index is valid, else O(F log F) for F files in the folder; plus one embedding.
    /// An origin that is an agent's namespace keeps the fact private to that agent, and only a fact in the same namespace is refreshed, so an agent never overwrites another's or the shared memory.
    /// A repeat keeps its date, id and origin, and counts as one more confirmation seen today. `replacing` is the id of a fact this one corrects: the new fact is saved first, then the old one is archived as superseded.
    /// A repeat keeps its writer unless the person confirmed it (`writer` is `.tool` or `.settings`), and its `did` unless a new one is given.
    @discardableResult
    public func remember(_ fact: String, source: String, origin: String = "", kind: MemoryKind = .fact, status: MemoryStatus = .confirmed,
                         on: String? = nil, until: String? = nil, replacing old: String? = nil, did: String? = nil, writer: MemoryWriter? = nil) async throws -> MemoryFact {
        let (text, quote) = try Self.checked(fact: fact, source: source)
        if let path = writer?.path, Self.learnedPaths.contains(path), forgottenKeys().contains(Self.forgetKey(text)) { throw MemoryError.forgotten }
        let (on, until) = (try Self.checked(date: on), try Self.checked(date: until))
        let replaced = try old.map { id in
            guard let found = self.fact(id: id), Self.namespace(of: found.origin) == Self.namespace(of: origin) else { throw MemoryError.unknown(id) }
            return found
        }
        let key = Self.dedupeKey(text), today = Self.day(now())
        let existing = scan().first { Self.dedupeKey($0.text) == key && Self.namespace(of: $0.origin) == Self.namespace(of: origin) && !$0.isExpired(on: today) && $0.id != replaced?.id }
        var saved = MemoryFact(id: existing?.id ?? Self.newID(), text: text, source: quote, created: existing?.created ?? now(), origin: existing?.origin ?? origin, kind: kind, status: status, on: on, until: until, seen: now(), supersedes: replaced?.id,
                               writer: writer, did: did.flatMap { $0.isEmpty ? nil : $0.clipped(characters: Self.maxSourceCharacters) })
        if let existing {
            (saved.kind, saved.status, saved.confirmations) = (kind == .fact ? existing.kind : kind, max(status, existing.status), existing.confirmations + 1)
            (saved.on, saved.until, saved.supersedes) = (on ?? existing.on, until ?? existing.until, replaced?.id ?? existing.supersedes)
            if writer?.path != .tool && writer?.path != .settings { saved.writer = existing.writer }
            (saved.did, saved.written, saved.handEdited, saved.pinned) = (saved.did ?? existing.did, existing.written, existing.handEdited, existing.pinned)
        }
        if writer?.path == .settings { ownerEdited = now() }
        saved = try await write(saved, operation: existing == nil ? "remember" : "update")
        if let replaced { try await archive(id: replaced.id, reason: .superseded, by: saved.id) }
        return saved
    }

    /// How far the reflect pass has read, or nil before its first run.
    public func reflectMark() -> ReflectMark? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? Data(contentsOf: directory.appendingPathComponent(".reflected"))).flatMap { try? decoder.decode(ReflectMark.self, from: $0) }
    }

    public func setReflectMark(_ mark: ReflectMark) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(mark).write(to: directory.appendingPathComponent(".reflected"), options: .atomic)
        } catch { throw DiskFull.mapped(error, saving: "what memory has read") }
    }

    /// Moves a fact to `archive/` and out of every search, unlike `forget`, which deletes it. Journaled, so `undo` puts it back.
    @discardableResult
    public func archive(id: String, reason: MemoryArchiveReason, by: String) async throws -> MemoryFact {
        guard var fact = fact(id: id) else { throw MemoryError.unknown(id) }
        fact.archive = .init(date: now(), reason: reason, by: by)
        fact = Self.stamped(fact)
        try replace(id, with: nil, operation: "archive", archive: .set(Self.render(fact)))
        return fact
    }

    /// The archived facts, newest first. Reads at most `limit` of the newest files.
    public func archived(limit: Int = MemoryStore.scanLimit) -> [MemoryFact] {
        files(in: archiveDirectory, ext: "md")
            .compactMap { url in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (url, $0) } }
            .sorted { $0.1 > $1.1 }.prefix(max(limit, 0)).compactMap { Self.load($0.0) }
            .sorted { ($0.archive?.date ?? .distantPast) > ($1.archive?.date ?? .distantPast) }
    }

    /// Brings an archived fact back as a plain fact.
    @discardableResult
    public func restore(id: String) throws -> MemoryFact {
        let url = archiveDirectory.appendingPathComponent(id + ".md")
        guard !id.contains("/"), var fact = Self.load(url), fact.archive != nil else { throw MemoryError.unknown(id) }
        fact.archive = nil
        fact = Self.stamped(fact)
        try replace(id, with: Self.render(fact), operation: "restore", archive: .set(nil))
        return fact
    }

    /// Rewrites a fact's text in place, keeping its id, source, date and origin. An agent (`namespace` set) revises only its own facts, never the shared memory or another agent's.
    /// `writer` nil keeps the fact's writer.
    @discardableResult
    public func revise(id: String, text: String, namespace: String? = nil, writer: MemoryWriter? = nil) async throws -> MemoryFact {
        guard let old = fact(id: id), namespace == nil || old.origin == namespace else { throw MemoryError.unknown(id) }
        let (checked, _) = try Self.checked(fact: text, source: old.source.isEmpty ? text : old.source)
        var saved = old
        saved.text = checked
        saved.writer = writer ?? old.writer
        if writer?.path == .settings { ownerEdited = now() }
        return try await write(saved, operation: "update")
    }

    /// Keeps the fact in mind ahead of every other, whatever its status, or lets it rank like the rest again.
    @discardableResult
    public func pin(id: String, _ on: Bool) async throws -> MemoryFact {
        guard var fact = fact(id: id) else { throw MemoryError.unknown(id) }
        fact.pinned = on
        ownerEdited = now()
        return try await write(fact, operation: "pin")
    }

    /// The person said it is right: confirmed, and seen today.
    @discardableResult
    public func confirm(id: String) async throws -> MemoryFact {
        guard var fact = fact(id: id) else { throw MemoryError.unknown(id) }
        (fact.status, fact.seen) = (.confirmed, now())
        ownerEdited = now()
        return try await write(fact, operation: "update")
    }

    /// Returns the fact as written, with its `written` stamp.
    @discardableResult
    private func write(_ fact: MemoryFact, operation: String) async throws -> MemoryFact {
        let saved = Self.stamped(fact)
        try replace(saved.id, with: Self.render(saved), operation: operation)
        if let vectors {
            vectors.prune { FileManager.default.fileExists(atPath: file($0).path) }
            _ = await MemoryVectors.within(embedBudget) { vectors.vector(id: saved.id, text: saved.text) }
        }
        return saved
    }

    /// The fact about to be written: `written` is now, in the whole seconds the front matter keeps, unless it was edited by hand, which keeps the old stamp so it stays protected.
    /// Wall-clock time, not `now`, because `load` compares it with the file's modification date.
    private static func stamped(_ fact: MemoryFact) -> MemoryFact {
        var fact = fact
        if !fact.handEdited { fact.written = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }
        return fact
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
        ownerEdited = now()
    }

    /// Undoes the newest saved change to this fact: the fact it created goes, or the text it replaced comes back. When a learning pass made it, the facts that pass archived for it
    /// (what an update replaced, the other half of a merge) come back too, if they are still archived by it. O(J * U) for J journal entries and U undone.
    public func undoChange(to id: String) async throws {
        let entries = journal()
        guard let entry = entries.first(where: { $0.factID == id && !Self.notUndone.contains($0.operation) }) else { throw MemoryError.unknown(id) }
        try await undo(entry.id)
        guard let group = entry.group else { return }
        for other in entries where other.group == group && other.operation == "archive" && other.factID != id
            && Self.load(archiveDirectory.appendingPathComponent(other.factID + ".md"))?.archive?.by == id {
            try await undo(other.id)
        }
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

    /// Leaves a tombstone saying when, on which device and why, so the forget reaches the other devices and a missing file never stands for one. Journaled, so `undo` brings the fact back.
    @discardableResult
    public func forget(id: String, reason: String = "", device: String = "") async throws -> MemoryFact {
        guard let fact = fact(id: id) else { throw MemoryError.unknown(id) }
        try replace(id, with: Self.tombstone(at: now(), by: device, reason: reason, key: Self.forgetKey(fact.text)), operation: "forget")
        ownerEdited = now()
        for run in onRemoved { await run(id) }
        return fact
    }

    /// `key` is the forgotten text's `forgetKey`: a hash, so the tombstone keeps nothing of what was forgotten yet still stops a background pass, on any device, from learning it again.
    private static func tombstone(at date: Date, by device: String, reason: String, key: String? = nil) -> String {
        "---\nforgotten: \(date.formatted(.iso8601))\nforgotten_by: \(json(device))\nforgotten_reason: \(json(reason))\n" + (key.map { "forgotten_key: \($0)\n" } ?? "") + "---\n"
    }

    /// Writers that act without the person asking, which may not bring back what they forgot.
    private static let learnedPaths: Set<MemoryWriter.Path> = [.reflect, .retrospective, .style]

    /// SHA-256 of the dedupe key, so a forgotten fact reworded only in case, punctuation or filler still matches.
    static func forgetKey(_ text: String) -> String {
        SHA256.hash(data: Data(dedupeKey(text).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The `forgotten_key`s of the indexed tombstones. O(T) reads for the T indexed files that hold no fact.
    private func forgottenKeys() -> Set<String> {
        _ = scan()
        return Set((indexed?.slots ?? []).filter { $0.fact == nil }.compactMap { Self.tombstoneField("forgotten_key", in: file($0.id)) })
    }

    /// When the file at `url` was forgotten, or nil when it is no tombstone.
    private static func forgotten(_ url: URL) -> Date? {
        tombstoneField("forgotten", in: url).flatMap { try? Date($0, strategy: .iso8601) }
    }

    private static func tombstoneField(_ key: String, in url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes, let text = String(data: data, encoding: .utf8), text.hasPrefix("---\n") else { return nil }
        return text.split(separator: "\n").dropFirst().prefix { $0 != "---" }.first { $0.hasPrefix(key + ": ") }.map { String($0.dropFirst(key.count + 2)) }
    }

    private static func json(_ text: String) -> String { (try? String(data: JSONEncoder().encode(text), encoding: .utf8)) ?? "\"\"" }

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
        let facts = scan()
        return Self.ranked(facts, against: query, lexicon: indexed?.lexicon ?? Lexicon(facts)).filter { $0.score > 0 }.map(\.fact)
    }

    /// The facts one reader may see: the shared memory and its own namespace, without those whose `until` has passed. A nil namespace is the shared memory alone, so no agent's facts reach a chat or another agent. O(F).
    private func visible(to namespace: String?) -> [MemoryFact] {
        let today = Self.day(now())
        return scan().filter { (Self.namespace(of: $0.origin) == nil || Self.namespace(of: $0.origin) == namespace) && !$0.isExpired(on: today) }
    }

    private static func namespace(of origin: String) -> String? { origin.hasPrefix("agent:") ? origin : nil }

    /// The fact with this id, else up to `limit` facts that match `query` by shared words or by meaning, best first. `namespace` is the agent asking, if any.
    /// `budget`, when set, replaces the store's embedding budget for this search.
    public func search(_ query: String, limit: Int, namespace: String? = nil, budget: Duration? = nil) async -> [MemoryFact] {
        if let exact = fact(id: query.trimmingCharacters(in: .whitespaces)), Self.namespace(of: exact.origin).map({ $0 == namespace }) ?? true { return [exact] }
        let facts = visible(to: namespace)
        let hits = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query, budget: budget ?? embedBudget), lexicon: indexed?.lexicon)
        return hits.filter { $0.score > 0 }.prefix(max(limit, 0)).map(\.fact)
    }

    /// The facts a request to forget `query` could mean: the one with that id, else the best match, or all the matches that tie for the most shared words when the words do not tell them apart. O(F log F).
    public func forgetCandidates(_ query: String, namespace: String? = nil) async -> [MemoryFact] {
        let found = await search(query, limit: 5, namespace: namespace)
        guard found.count > 1 else { return found }
        let wanted = Self.terms(of: query)
        let shared = found.map { Self.terms(of: $0.text).intersection(wanted).count }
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

    /// What is always in mind within `limit` characters: the profile and `instructions` first, then the confirmed and pinned facts, at most `factsCeiling` of them, ranked pinned, people, plans and events,
    /// preferences, the rest, newest first within each. A sensitive fact stays out unless pinned. Each fact costs its line, "\n- " and its `labeled` text.
    /// A fact that would not fit even the largest limit is journaled once as moved out of mind; it stays in the store and in recall. O(F log F).
    public func core(instructions: String, limit: Int, namespace: String? = nil) -> MemoryCore {
        let about = profileLines().joined(separator: "\n"), owner = about.count + instructions.count
        let candidates = visible(to: namespace).filter { $0.pinned || ($0.status == .confirmed && !MemorySuggestions.isSensitive($0.text)) }
            .map { (fact: $0, rank: Self.rank($0)) }.sorted { ($0.rank, $1.fact.created, $0.fact.id) < ($1.rank, $0.fact.created, $1.fact.id) }.map(\.fact)
        let (kept, out, used) = Self.fit(candidates, room: min(Self.factsCeiling, max(limit - owner, 0)))
        // Only the shared memory's moves are journaled: an agent's view holds other facts, and journaling both would flip each fact in and out.
        if namespace == nil { noteMovedOut(Self.fit(candidates, room: min(Self.factsCeiling, max(Self.alwaysOnCeiling - owner, 0))).out) }
        return MemoryCore(aboutYou: about, howRickWorks: instructions, facts: kept, movedOut: out, used: min(owner, limit) + used, limit: limit, ownerEdited: ownerEdited)
    }

    private static func rank(_ fact: MemoryFact) -> Int {
        if fact.pinned { return 0 }
        if peopleShape.hasMatch(in: fact.text) { return 1 }
        switch fact.kind {
        case .plan, .event: return 2
        case .preference: return 3
        case .fact, .possession: return 4
        }
    }

    /// `facts` in order, each while its line fits what is left of `room`. O(F).
    private static func fit(_ facts: [MemoryFact], room: Int) -> (kept: [MemoryFact], out: [MemoryFact], used: Int) {
        var kept: [MemoryFact] = [], out: [MemoryFact] = [], used = 0
        for fact in facts {
            let size = fact.labeled.count + 3
            if used + size <= room { kept.append(fact); used += size } else { out.append(fact) }
        }
        return (kept, out, used)
    }

    /// Journals each fact in `out` not journaled before, and forgets those back in mind, so a fact that moves out again is journaled again. One file write when the set changed. O(out + journaled).
    private func noteMovedOut(_ out: [MemoryFact]) {
        let file = directory.appendingPathComponent(".moved-out.json")
        let known = movedOutJournaled ?? (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        let current = Set(out.map(\.id))
        movedOutJournaled = current
        guard current != known else { return }
        for fact in out where !known.contains(fact.id) { journalOnly("move_out", factID: fact.id) }
        do { try JSONEncoder().encode(current).write(to: file, options: .atomic) } catch { RickLog.error("Memory could not save which facts moved out of mind: \(error.localizedDescription)") }
    }

    /// A journal entry for a change that leaves the fact file as it is.
    private func journalOnly(_ operation: String, factID: String) {
        let text = try? String(contentsOf: file(factID), encoding: .utf8)
        lastStamp = max(Int(now().timeIntervalSince1970 * 1000), lastStamp + 1)
        let entry = MemoryJournalEntry(id: "\(lastStamp)-\(Self.newID())", date: now(), operation: operation, factID: factID, before: text, after: text)
        do {
            try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: journalDirectory.appendingPathComponent(entry.id + ".json"), options: .atomic)
        } catch { RickLog.error("Memory could not journal a fact moving out of mind: \(error.localizedDescription)") }
    }

    /// The prompt characters one message's extra memory may use: 3% of the window, at most `recallCeiling`.
    public static func recallCharacters(contextTokens: Int) -> Int {
        min(Int(RickLimits.Tokens.characters(tokens: Double(max(contextTokens, 0)) * messageShare)), recallCeiling)
    }

    /// Facts for one message, as many as fit `characters` and at most `limit`: the best matches for `query`, then facts saved since `since`, leaving out those the `shown` memory note already lists. O(F log F).
    public func recall(matching query: String, shown: String, since: Date, characters: Int, limit: Int = recallFacts, namespace: String? = nil) async -> [MemoryFact] {
        Self.recalled(from: await recallCandidates(matching: query, since: since, namespace: namespace), shown: shown, characters: characters, limit: limit)
    }

    /// What `recall` chooses from, in its order: the matches for `query`, best first, then the facts saved since `since`. It does not depend on what `shown` lists, so it can be read while the memory note is.
    /// `budget`, when set, replaces the store's embedding budget for this read.
    public func recallCandidates(matching query: String, since: Date, namespace: String? = nil, budget: Duration? = nil) async -> [MemoryFact] {
        let facts = visible(to: namespace)
        let matched = Self.fused(facts, against: query, similarity: await similarities(of: facts, to: query, budget: budget ?? embedBudget), lexicon: indexed?.lexicon).filter { $0.score > 0 }.map(\.fact)
        return matched + facts.filter { $0.created >= since }
    }

    /// The first `limit` of `candidates` that `shown` does not list, once each, whose `recallLine`s fit `characters`. O(candidates).
    public static func recalled(from candidates: [MemoryFact], shown: String, characters: Int, limit: Int = recallFacts) -> [MemoryFact] {
        var used = 0, seen = Set<String>(), kept: [MemoryFact] = []
        for fact in candidates where kept.count < limit {
            let line = fact.recallLine
            guard !shown.contains("- " + fact.labeled), seen.insert(fact.id).inserted, used + line.count + 3 <= characters else { continue }
            kept.append(fact)
            used += line.count + 3
        }
        return kept
    }

    /// Archives what has stopped holding and merges duplicates, by the rules of `MemoryLint`; no model reads anything. Reads every fact file, not just `scanLimit`: O(F) reads, then O(F) hashing, once a day off the hot path. Returns what it did.
    @discardableResult
    public func lint(now: Date = Date()) async -> [MemoryLint.Action] {
        purgeTombstones(now: now)
        return await apply(MemoryLint.plan(allFacts(), today: Self.day(now), now: now))
    }

    /// Removes the tombstones older than `MemoryLint.tombstoneDays`; by then every device has had the forget. Not journaled: a tombstone holds no fact. O(F) reads.
    private func purgeTombstones(now: Date) {
        for url in files(in: directory, ext: "md") where MemoryLint.isExpired(tombstone: Self.forgotten(url), now: now) {
            do { try FileManager.default.removeItem(at: url) } catch { RickLog.error("Memory could not remove an old tombstone: \(error.localizedDescription)") }
        }
    }

    /// `MemoryLint.planLessons` applied to this store (the lessons store), then usage counts of lessons no longer here are dropped. Daily. O(L log L) for L lesson files.
    /// A lesson with no usage entry, such as one kept before counting existed, starts its unused clock now, so it gets a full window of real counting before it can expire.
    @discardableResult
    public func lintLessons(now: Date = Date()) async -> [MemoryLint.Action] {
        purgeTombstones(now: now)
        let lessons = allFacts()
        var counts = usage()
        let untracked = lessons.filter { counts[$0.id] == nil }
        for lesson in untracked { counts[lesson.id] = MemoryUsage(since: now) }
        if !untracked.isEmpty { saveUsage(counts) }
        let done = await apply(MemoryLint.planLessons(lessons, usage: counts, now: now))
        let kept = counts.filter { fact(id: $0.key) != nil }
        if kept.count != counts.count { saveUsage(kept) }
        return done
    }

    /// Every fact file in the folder, not just the `scanLimit` newest. O(F) reads.
    private func allFacts() -> [MemoryFact] {
        files(in: directory, ext: "md").filter { $0.deletingPathExtension().lastPathComponent != Self.profileID }.compactMap(Self.load)
    }

    private func apply(_ actions: [MemoryLint.Action]) async -> [MemoryLint.Action] {
        var done: [MemoryLint.Action] = []
        for action in actions {
            do {
                switch action {
                case .archive(let id, let reason, let by): try await archive(id: id, reason: reason, by: by)
                case .confirm(let id, let confirmations):
                    guard var fact = fact(id: id) else { continue }
                    fact.confirmations = confirmations
                    try await write(fact, operation: "update")
                }
                done.append(action)
            } catch { RickLog.error("Memory maintenance could not apply a change: \(error.localizedDescription)") }
        }
        return done
    }

    /// The newest journal entry for this fact. Reads files newest first and stops at the match, not all `journalLimit`.
    public func lastChange(of factID: String) -> MemoryJournalEntry? {
        files(in: journalDirectory, ext: "json").sorted { $0.lastPathComponent > $1.lastPathComponent }.lazy
            .compactMap { try? JSONDecoder().decode(MemoryJournalEntry.self, from: Data(contentsOf: $0)) }.first { $0.factID == factID && $0.operation != "move_out" }
    }

    /// The newest `limit` entries, newest first. Reads only those files. O(J log J) to order the J names.
    public func journal(limit: Int = MemoryStore.journalLimit) -> [MemoryJournalEntry] {
        files(in: journalDirectory, ext: "json").sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(max(limit, 0))
            .compactMap { try? JSONDecoder().decode(MemoryJournalEntry.self, from: Data(contentsOf: $0)) }
    }

    /// Entries `undoChange` steps past: an undo, and a move out of mind, which changed no file.
    private static let notUndone: Set<String> = ["undo", "move_out"]

    /// Puts the fact file back as it was before this entry, with its writer and protection as they were. The rewrite moves the file's modification date, so `written` moves with it:
    /// to now for a file Rick wrote, and to a minute before for one edited outside Rick, so it still reads as edited. The undo is itself journaled.
    public func undo(_ entryID: String) async throws {
        guard let entry = journal().first(where: { $0.id == entryID }) else { throw MemoryError.unknown(entryID) }
        let restoresArchive = ["archive", "restore"].contains(entry.operation) || entry.archived != nil
        let moment = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        // A fact undone back to before it existed leaves a tombstone, so the other devices let it go too; one that goes back to the archive keeps its archived copy instead.
        let before = entry.before.map { Self.restamped($0, at: entry.beforeHandEdited == true ? moment.addingTimeInterval(-60) : moment) }
            ?? (restoresArchive || entry.factID == Self.profileID ? nil : Self.tombstone(at: now(), by: "", reason: "undone"))
        try replace(entry.factID, with: before, operation: "undo", archive: restoresArchive ? .set(entry.archived) : .keep)
        if entry.before == nil { for run in onRemoved { await run(entry.factID) } }
    }

    /// The file text with its front matter's `written` set to `date`; unchanged when it has none (written by hand, or saved before the stamp).
    private static func restamped(_ text: String, at date: Date) -> String {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n"),
              let line = text.range(of: #"(?m)^written: .*$"#, options: .regularExpression, range: text.startIndex..<end.lowerBound) else { return text }
        return text.replacingCharacters(in: line, with: "written: " + date.formatted(.iso8601))
    }

    /// Undoes every change journaled under `group`, newest first, skipping an entry whose fact file no longer reads as that entry's `after` (someone changed it since). Returns how many were undone. O(J * U) for J journal entries (at most `journalLimit`) and U undone, since each undo reads the journal.
    @discardableResult
    public func undoGroup(_ group: String) async -> Int {
        var undone = 0
        for entry in journal() where entry.group == group && entry.operation != "undo" {
            guard (try? String(contentsOf: file(entry.factID), encoding: .utf8)) == entry.after else { continue }
            do { try await undo(entry.id); undone += 1 } catch { RickLog.error("Memory could not undo a learned change: \(error.localizedDescription)") }
        }
        return undone
    }

    /// Deletes every fact, the profile, `archive/`, `.journal/`, `.vectors` and `.usage.json`, keeping `.reflected` so the reflect pass does not learn the same messages again.
    /// Each fact, archived ones included, leaves a tombstone and the profile an empty file, so the other devices forget them too. Runs `whenRemoved` for each fact. No undo. Returns the count. O(F).
    @discardableResult
    public func forgetAll(device: String = "") async throws -> Int {
        let facts = files(in: directory, ext: "md")
        let ids = allFacts().map(\.id), retired = archived().map(\.id), hadProfile = FileManager.default.fileExists(atPath: file(Self.profileID).path)
        let folders = [archiveDirectory, journalDirectory, directory.appendingPathComponent(".vectors", isDirectory: true), usageFile, directory.appendingPathComponent(".moved-out.json")]
        (indexed, vectorMemo, recalls, lastShown, movedOutJournaled, ownerEdited) = (nil, [:], [], [], nil, now())
        let tombstone = Data(Self.tombstone(at: now(), by: device, reason: "forgot everything").utf8)
        try locked { _ in
            for url in facts + folders where FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            for id in ids + retired { try tombstone.write(to: file(id), options: .atomic) }
            if hadProfile { try Data("# About the user\n".utf8).write(to: file(Self.profileID), options: .atomic) }
        }
        for id in ids {
            for run in onChanged { run(id) }
            for run in onRemoved { await run(id) }
        }
        return ids.count
    }

    private var usageFile: URL { directory.appendingPathComponent(".usage.json") }

    /// Use counts by lesson id; empty when the file is missing or does not decode.
    public func usage() -> [String: MemoryUsage] {
        (try? Data(contentsOf: usageFile)).flatMap { try? JSONDecoder().decode([String: MemoryUsage].self, from: $0) } ?? [:]
    }

    /// One atomic write. O(L).
    private func saveUsage(_ counts: [String: MemoryUsage]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(counts).write(to: usageFile, options: .atomic)
        } catch { RickLog.error("Memory could not save how lessons were used: \(error.localizedDescription)") }
    }

    /// Counts one injection for each id and remembers them as what `conversation` was last shown (in memory, newest 32 conversations). O(L).
    public func noteInjected(_ ids: [String], conversation: String?) {
        // A turn that showed no lessons must not leave an older turn's for a correction to count against.
        guard !ids.isEmpty else { lastShown.removeAll { $0.conversation == conversation }; return }
        var counts = usage()
        for id in ids {
            counts[id, default: MemoryUsage()].injected += 1
            counts[id]?.lastInjected = now()
        }
        saveUsage(counts)
        guard let conversation else { return }
        lastShown.removeAll { $0.conversation == conversation }
        lastShown.append((conversation, ids))
        if lastShown.count > Self.recallTasksKept { lastShown.removeFirst() }
    }

    /// The person opened a turn in `conversation` with a correction: each lesson that conversation was last shown counts one miss, once. O(L).
    public func noteCorrected(conversation: String) {
        guard let index = lastShown.firstIndex(where: { $0.conversation == conversation }) else { return }
        var counts = usage()
        for id in lastShown.remove(at: index).ids { counts[id, default: MemoryUsage()].misses += 1 }
        saveUsage(counts)
    }

    private enum ArchiveChange { case keep, set(String?) }

    /// Writes (or with nil text removes) the fact file and, for `archive`, sets or removes its copy in `archive/`, all under one lock and one journal entry.
    private func replace(_ id: String, with text: String?, operation: String, archive: ArchiveChange = .keep) throws {
        let url = file(id), archiveURL = archiveDirectory.appendingPathComponent(id + ".md")
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        if case .set(.some) = archive { try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true) }
        try locked { held in
            let before = try? String(contentsOf: url, encoding: .utf8)
            let archivedBefore: String? = if case .set = archive { try? String(contentsOf: archiveURL, encoding: .utf8) } else { nil }
            let valid = held && indexed?.stamp == Self.stamp(of: directory, profile: file(Self.profileID))
            lastStamp = max(Int(now().timeIntervalSince1970 * 1000), lastStamp + 1)
            let entry = MemoryJournalEntry(id: "\(lastStamp)-\(Self.newID())", date: now(), operation: operation, factID: id, before: before, after: text, archived: archivedBefore,
                                           group: MemoryJournalEntry.currentGroup, beforeHandEdited: before == nil ? nil : Self.load(url)?.handEdited)
            do {
                try JSONEncoder().encode(entry).write(to: journalDirectory.appendingPathComponent(entry.id + ".json"), options: .atomic)
                if case .set(let copy) = archive {
                    if let copy { try Data(copy.utf8).write(to: archiveURL, options: .atomic) } else { try? FileManager.default.removeItem(at: archiveURL) }
                }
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

    /// Sees an edit made in place, which leaves the folder's date alone: re-reads only the indexed files whose modification date moved, and drops the index only when the folder itself changed.
    /// O(S) stats for the S indexed files plus O(C * S log S) for C changed ones, so a surface may call it on every reload without making the next turn read every file.
    public func refresh() {
        guard var index = indexed, index.stamp == Self.stamp(of: directory, profile: file(Self.profileID)) else { indexed = nil; return }
        for slot in index.slots {
            let url = file(slot.id)
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { indexed = nil; return }
            if modified != slot.modified { index.put(.init(id: slot.id, modified: modified, fact: Self.load(url))) }
        }
        indexed = index
    }

    /// Another device's records landed as files, not through a save: reads the folder again and runs `whenChanged` for each id. O(S) stats for S indexed files, plus the callbacks.
    public func synced(_ ids: [String]) {
        refresh()
        for id in ids { for run in onChanged { run(id) } }
    }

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

    /// Cosine similarity of `query` to each fact that could be embedded within `budget`; facts that could not are left out. Empty, and logged once, when there is no embedder or it did not answer.
    /// O(F * d) for F facts of d dimensions (F is at most `scanLimit`, 10,000), with no file reads or embeddings once the facts are in `vectorMemo`. `scanLimit` sits where a linear scan stops being cheap: raise it only together with an approximate nearest neighbor index.
    private func similarities(of facts: [MemoryFact], to query: String, budget: Duration) async -> [String: Float] {
        guard !facts.isEmpty, !Self.fold(query).isEmpty else { return [:] }
        let span = Perf.begin(.memorySearch)
        defer { Perf.end(span, "facts=\(facts.count)") }
        let deadline = ContinuousClock.now + budget
        guard let vectors else { return keywordsOnly("this Mac has no sentence embedding for the language") }
        guard let asked = await MemoryVectors.within(budget, { vectors.embed(query) }) else { return keywordsOnly("the embedding model gave no answer in time") }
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

    /// Whether one of `facts` says exactly this, ignoring case, punctuation and filler: saving it again would only confirm that fact. O(F).
    public static func repeats(_ text: String, among facts: [MemoryFact]) -> Bool {
        let key = dedupeKey(text)
        return facts.contains { dedupeKey($0.text) == key }
    }

    /// Words and numbers in order, without the filler; the folded text when nothing else is left. O(length).
    static func dedupeKey(_ text: String) -> String {
        let folded = fold(text)
        let key = folded.split { !$0.isLetter && !$0.isNumber }.filter { !dedupeFiller.contains($0) }.joined(separator: " ")
        return key.isEmpty ? folded : key
    }

    /// The words and CJK bigrams a fact or query is matched on: plurals folded, filler left out.
    static func terms(of text: String) -> Set<String> {
        Set(Terms.of(text).map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 }.filter { !stopWords.contains($0) })
    }

    /// Summed rarity of the shared terms first (see `Lexicon`), then newest. Facts that share nothing still follow, newest first. O(F * query terms + F log F).
    private static func ranked(_ facts: [MemoryFact], against query: String, lexicon: Lexicon) -> [(fact: MemoryFact, score: Double)] {
        let wanted = lexicon.weights(of: query)
        return facts.map { ($0, lexicon.score($0, wanted)) }
            .enumerated().sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }.map(\.element)
    }

    /// Every fact, best match first, with its fused score (0 when nothing matched). Reciprocal rank fusion of the shared-word order and the order of facts with a similarity of at least `minimumSimilarity`; equal scores keep `facts` order, newest first, with tentative facts after the rest.
    /// With no `similarity` this is the shared-word order. `lexicon` is the store's kept term counts; without it they are counted from `facts`. O(F log F).
    static func fused(_ facts: [MemoryFact], against query: String, similarity: [String: Float], lexicon: Lexicon? = nil) -> [(fact: MemoryFact, score: Double)] {
        let byWords = ranked(facts, against: query, lexicon: lexicon ?? Lexicon(facts)).filter { $0.score > 0 }.map(\.fact.id)
        let byMeaning = facts.enumerated().compactMap { index, fact in similarity[fact.id].map { (id: fact.id, score: $0, index: index) } }
            .filter { Double($0.score) >= minimumSimilarity }.sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }.map(\.id)
        var weight: [String: Double] = [:]
        for order in [byWords, byMeaning] {
            for (rank, id) in order.enumerated() { weight[id, default: 0] += 1 / (fusionOffset + Double(rank + 1)) }
        }
        let scored = facts.enumerated().map { (fact: $0.element, score: weight[$0.element.id] ?? 0, firm: $0.element.status == .tentative ? 0 : 1, index: -$0.offset) }
        return scored.sorted { ($0.score, $0.firm, $0.index) > ($1.score, $1.firm, $1.index) }.map { (fact: $0.fact, score: $0.score) }
    }

    private static func render(_ fact: MemoryFact) -> String {
        let quote = { (text: String) in (try? String(data: JSONEncoder().encode(text), encoding: .utf8)) ?? "\"\"" }
        var keys = ["created: \(fact.created.formatted(.iso8601))", "source: \(quote(fact.source))"]
        if !fact.origin.isEmpty { keys.append("origin: \(fact.origin)") }
        if fact.kind != .fact { keys.append("kind: \(fact.kind.rawValue)") }
        if fact.status != .confirmed { keys.append("status: \(fact.status.rawValue)") }
        if fact.pinned { keys.append("pinned: true") }
        if let on = fact.on { keys.append("on: \(on)") }
        if let until = fact.until { keys.append("until: \(until)") }
        if let seen = fact.seen { keys.append("seen: \(seen.formatted(.iso8601))") }
        if fact.confirmations != 1 { keys.append("confirmations: \(fact.confirmations)") }
        if let supersedes = fact.supersedes { keys.append("supersedes: \(supersedes)") }
        if let archive = fact.archive { keys += ["archived: \(archive.date.formatted(.iso8601))", "reason: \(archive.reason.rawValue)", "by: \(archive.by)"] }
        if let writer = fact.writer {
            keys.append("via: \(writer.path.rawValue)")
            if let message = writer.messageID, !message.isEmpty { keys.append("message: \(message)") }
            if let surface = writer.surface, !surface.isEmpty { keys.append("surface: \(surface)") }
        }
        if let did = fact.did { keys.append("did: \(quote(did))") }
        if let written = fact.written { keys.append("written: \(written.formatted(.iso8601))") }
        return "---\n" + keys.joined(separator: "\n") + "\n---\n\(fact.text)\n"
    }

    /// `YYYY-MM-DD` in the person's time zone.
    static func day(_ date: Date) -> String { date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }

    /// The date as `YYYY-MM-DD`, nil for none, or the error for anything else.
    public static func checked(date: String?) throws -> String? {
        guard let date = date?.trimmingCharacters(in: .whitespaces), !date.isEmpty else { return nil }
        guard date.count == 10, let parsed = try? Date(date, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()), day(parsed) == date else { throw MemoryError.date(date) }
        return date
    }

    /// A file without front matter is a plain fact written by hand. Anything unreadable is nil. A key it does not know, or a value it cannot read, takes the default.
    private static func load(_ url: URL) -> MemoryFact? {
        guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes, let content = String(data: data, encoding: .utf8) else { return nil }
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        var fact = MemoryFact(id: url.deletingPathExtension().lastPathComponent, text: "", source: "", created: modified ?? .distantPast)
        var archived: Date?, reason: MemoryArchiveReason?, by = ""
        var via: MemoryWriter.Path?, message: String?, surface: String?
        if lines.first == "---" {
            guard let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch line[..<colon] {
                case "created": if let date = try? Date(value, strategy: .iso8601) { fact.created = date }
                case "source": fact.source = (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? value
                case "origin": fact.origin = value
                case "kind": fact.kind = MemoryKind(rawValue: value) ?? .fact
                case "status": fact.status = MemoryStatus(file: value) ?? .confirmed
                case "pinned": fact.pinned = value == "true"
                case "on": fact.on = (try? checked(date: value)) ?? nil
                case "until": fact.until = (try? checked(date: value)) ?? nil
                case "seen": fact.seen = try? Date(value, strategy: .iso8601)
                case "confirmations": fact.confirmations = max(Int(value) ?? 1, 1)
                case "supersedes": fact.supersedes = value.isEmpty ? nil : value
                case "archived": archived = try? Date(value, strategy: .iso8601)
                case "reason": reason = MemoryArchiveReason(rawValue: value)
                case "by": by = value
                case "via": via = MemoryWriter.Path(rawValue: value)
                case "message": message = value.isEmpty ? nil : value
                case "surface": surface = value.isEmpty ? nil : value
                case "did": fact.did = value.isEmpty ? nil : (try? JSONDecoder().decode(String.self, from: Data(value.utf8))) ?? value
                case "written": fact.written = try? Date(value, strategy: .iso8601)
                default: break
                }
            }
            lines.removeSubrange(...end)
        }
        if let archived, let reason { fact.archive = .init(date: archived, reason: reason, by: by) }
        fact.writer = via.map { MemoryWriter(path: $0, messageID: message, surface: surface) }
        if let written = fact.written, let modified { fact.handEdited = modified > written.addingTimeInterval(2) }
        fact.text = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return fact.text.isEmpty ? nil : fact
    }
}
