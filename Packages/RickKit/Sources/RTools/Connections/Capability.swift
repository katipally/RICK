import Foundation
import RToolsCore
import os

/// One thing Rick could do, and whether it works on this Mac right now. Only a probe result ever makes it `ready`.
public struct Capability: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable { case tool, skill, mcp, app, cli }
    public enum Status: Sendable, Equatable {
        case ready
        /// Present but blocked until the user does something, such as granting access.
        case needsSetup(String)
        case unavailable(String)

        public var isReady: Bool { self == .ready }
        public var reason: String? {
            switch self { case .ready: nil; case .needsSetup(let why), .unavailable(let why): why }
        }
    }

    public let kind: Kind
    public let name: String
    public let summary: String
    public var keywords: [String]
    public var status: Status
    public var id: String { "\(kind.rawValue):\(name)" }

    public init(kind: Kind, name: String, summary: String, keywords: [String] = [], status: Status = .ready) {
        self.kind = kind; self.name = name; self.summary = summary; self.keywords = keywords; self.status = status
    }
}

/// Every capability by name and meaning, searchable without sending any of their schemas to the model.
/// The index is built once, when the catalog is: BM25 over stemmed words, where a word in the name or the keywords counts three times a word in the description.
public struct CapabilityCatalog: Sendable {
    public let entries: [Capability]
    /// Stemmed word to (entry, weighted count), with `words` as the sorted keys so a prefix is a binary search.
    private let postings: [String: [(entry: Int, count: Double)]]
    private let words: [String]
    /// Weighted words per entry, and their mean.
    private let lengths: [Double]
    private let meanLength: Double
    private static let nameWeight = 3.0, keywordWeight = 3.0, summaryWeight = 1.0
    private static let saturation = 1.5, lengthEffect = 0.75
    /// How much of a word's score a longer word it begins earns, so "cal" reaches "calendar".
    private static let prefixShare = 0.5

    /// O(total words in all entries + distinct words x log distinct words).
    public init(_ entries: [Capability]) {
        var postings: [String: [(entry: Int, count: Double)]] = [:]
        var lengths: [Double] = []
        var stems: [String: String] = [:]
        for (index, entry) in entries.enumerated() {
            let counts = Self.weightedWords(of: entry, stems: &stems)
            for (word, count) in counts { postings[word, default: []].append((index, count)) }
            lengths.append(counts.values.reduce(0, +))
        }
        self.entries = entries; self.postings = postings; words = postings.keys.sorted()
        self.lengths = lengths; meanLength = max(lengths.reduce(0, +) / Double(max(lengths.count, 1)), 1)
    }

    private struct Wording: Hashable { var name: String; var keywords: [String]; var summary: String }
    private static let counted = OSAllocatedUnfairLock(initialState: [Wording: [String: Double]]())
    private static let countedLimit = 4_096

    /// An entry's stemmed words with their weights. Remembered by wording, so the apps and commands a turn indexes again are not tokenized again; the memory is cleared past `countedLimit` wordings. O(words) for a new wording.
    private static func weightedWords(of entry: Capability, stems: inout [String: String]) -> [String: Double] {
        let wording = Wording(name: entry.name, keywords: entry.keywords, summary: entry.summary)
        if let known = counted.withLock({ $0[wording] }) { return known }
        var made: [String: Double] = [:]
        for (text, weight) in [(entry.name, nameWeight), (entry.keywords.joined(separator: " "), keywordWeight), (entry.summary, summaryWeight)] {
            for word in words(in: text, stems: &stems) { made[word, default: 0] += weight }
        }
        counted.withLock { [made] in if $0.count >= countedLimit { $0.removeAll() }; $0[wording] = made }
        return made
    }

    /// Words that say nothing about which capability is meant, so a query such as "what is on my calendar" does not match a name that contains "on".
    private static let stopWords: Set<String> = ["the", "and", "for", "with", "you", "are", "not", "this", "that", "from", "into", "what", "how", "can", "all", "any", "has", "have", "was", "but", "use", "via", "on", "to", "my", "do", "is", "of", "in", "it", "me", "an", "or", "at"]

    /// The distinct stemmed words of `text` that say something about what is meant.
    static func terms(in text: String) -> Set<String> { Set(words(in: text).filter { !stopWords.contains($0) }) }

    static func words(in text: String) -> [String] {
        var stems: [String: String] = [:]
        return words(in: text, stems: &stems)
    }

    /// `stems` remembers each distinct word's stem, so entries that share their wording (every installed app's summary) stem it once. O(words in text).
    private static func words(in text: String, stems: inout [String: String]) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.compactMap { piece in
            guard piece.count > 1 else { return nil }
            let word = String(piece)
            if let known = stems[word] { return known }
            let made = stem(word)
            stems[word] = made
            return made
        }
    }

    /// Plural and verb endings off, so "reminders", "reminding" and "remind" meet. Query and index use the same rules, so a stem need not be a word.
    static func stem(_ word: String) -> String {
        var stem = word
        for (suffix, replacement, shortest) in [("ies", "y", 5), ("sses", "ss", 6), ("ches", "ch", 6), ("shes", "sh", 6), ("xes", "x", 5)] where stem.count >= shortest && stem.hasSuffix(suffix) {
            return String(stem.dropLast(suffix.count)) + replacement
        }
        if stem.count > 3, stem.hasSuffix("s"), !stem.hasSuffix("ss"), !stem.hasSuffix("us"), !stem.hasSuffix("is") { stem.removeLast() }
        for (suffix, shortest) in [("ing", 6), ("ed", 5), ("er", 7)] where stem.count >= shortest && stem.hasSuffix(suffix) {
            stem.removeLast(suffix.count)
            if suffix != "er", let last = stem.last, last == stem.dropLast().last, !"aeioulsz".contains(last) { stem.removeLast() }
            return stem
        }
        if stem.count > 3, stem.hasSuffix("e") { stem.removeLast() }
        return stem
    }

    public struct Page: Sendable, Equatable {
        public var matches: [Capability]
        public var total: Int
        public var offset: Int
        public var end: Bool { offset + matches.count >= total }
        /// Apps an empty search left out past its `appLimit`, not counted in `total`.
        public var hiddenApps = 0
    }

    /// The words that name a kind, as the query stems them. A search made of only these lists that kind instead of matching words.
    private static let kindWords: [String: Capability.Kind] = ["skill": .skill, "mcp": .mcp, "server": .mcp, "app": .app, "cli": .cli, "tool": .tool]
    /// What a search with no words lists first. A tool is listed only for a provider whose `find` loads tools.
    private static let browseOrder: [Capability.Kind] = [.skill, .mcp, .tool, .cli, .app]

    /// Entries that share words with `query`, best BM25 score first; ready ones ahead of blocked ones at equal score, and an entry named exactly as the query first of all.
    /// An empty query, or one of only kind words ("skills", "what apps"), lists by kind (skills, servers, tools, command line tools, apps), ready first; a kind word lists just that kind. With `appLimit`, an empty query lists that many apps and counts the rest in `hiddenApps`.
    /// A word also matches longer words it begins, at half weight. Entries scoring below `minimumScore` are left out.
    /// O(postings of the query's words and their prefixes + matches x log matches).
    public func search(_ query: String, kinds: Set<Capability.Kind> = Set(Capability.Kind.allCases), offset: Int = 0, limit: Int = 8, minimumScore: Double = 0, appLimit: Int? = nil) -> Page {
        var score: [Int: Double] = [:]
        let asked = Self.terms(in: query)
        func add(_ word: String, share: Double) {
            guard let hits = postings[word] else { return }
            let idf = log(1 + (Double(entries.count) - Double(hits.count) + 0.5) / (Double(hits.count) + 0.5))
            for hit in hits {
                let frequency = hit.count * (Self.saturation + 1) / (hit.count + Self.saturation * (1 - Self.lengthEffect + Self.lengthEffect * lengths[hit.entry] / meanLength))
                score[hit.entry, default: 0] += share * idf * frequency
            }
        }
        for word in asked {
            add(word, share: 1)
            guard word.count >= 3 else { continue }
            var at = words.partitionPoint { $0 < word }
            while at < words.count, words[at].hasPrefix(word) {
                if words[at] != word { add(words[at], share: Self.prefixShare) }
                at += 1
            }
        }
        let exact = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let named = Set(asked.compactMap { Self.kindWords[$0] })
        let browsing = asked.isEmpty || asked.allSatisfy { Self.kindWords[$0] != nil }
        let wanted = browsing && !asked.isEmpty ? kinds.intersection(named) : kinds
        let candidates = browsing ? Array(entries.indices) : Array(score.keys)
        let rank = Dictionary(uniqueKeysWithValues: Self.browseOrder.enumerated().map { ($1, $0) })
        var ranked = candidates.filter { wanted.contains(entries[$0].kind) && score[$0, default: 0] >= minimumScore }.sorted {
            let (a, b) = (entries[$0], entries[$1])
            let (isNamed, other) = (a.name.lowercased() == exact, b.name.lowercased() == exact)
            if isNamed != other { return isNamed }
            if !browsing, score[$0] != score[$1] { return score[$0, default: 0] > score[$1, default: 0] }
            if browsing, rank[a.kind] != rank[b.kind] { return rank[a.kind, default: 0] < rank[b.kind, default: 0] }
            if a.status.isReady != b.status.isReady { return a.status.isReady }
            return (a.name, $0) < (b.name, $1)
        }
        var hiddenApps = 0
        if let appLimit, asked.isEmpty {
            let apps = ranked.filter { entries[$0].kind == .app }
            if apps.count > appLimit {
                let hidden = Set(apps.dropFirst(appLimit))
                ranked.removeAll { hidden.contains($0) }
                hiddenApps = hidden.count
            }
        }
        let start = min(max(offset, 0), ranked.count)
        return Page(matches: ranked[start...].prefix(max(limit, 0)).map { entries[$0] }, total: ranked.count, offset: start, hiddenApps: hiddenApps)
    }

    public func entry(_ kind: Capability.Kind, _ name: String) -> Capability? { entries.first { $0.kind == kind && $0.name == name } }

    /// What is not working right now, for the turn context, so the model does not promise it. Empty when everything is.
    /// `accessibilityOff` comes from the system and is named first; only blocked entries count toward `limit`. `ungranted` (app names, see `ungrantedApps`) lacks only AppleEvent scripting, so the line sends the model to the driver on them instead of telling it to give up.
    public func blockedLine(limit: Int = 6, excluding hidden: Set<String> = [], accessibilityOff: Bool = false, ungranted: [String] = []) -> String {
        let blocked = entries.filter { !$0.status.isReady && $0.kind != .app && $0.kind != .cli && !hidden.contains($0.name) }
        let broken = (accessibilityOff ? ["computer: Accessibility is off for Rick"] : []) + blocked.prefix(limit).map { "\($0.name) (\($0.status.reason ?? "unavailable"))" }
        guard !broken.isEmpty || !ungranted.isEmpty else { return "" }
        let unusable = broken.isEmpty ? "" : "\(broken.joined(separator: "; "))\(blocked.count > limit ? "; and \(blocked.count - limit) more" : ""). Say so instead of trying them."
        let scripting = ungranted.isEmpty ? "" : "per-app scripting of \(ungranted.joined(separator: ", ")) is off, so drive it with the driver tools and never ask the user to grant it."
        return "Not working right now: " + [unusable, scripting].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The names among `candidates` that `words` mentions and whose app Rick may not script yet (`granted` never prompts), sorted and capped so the same state gives the same bytes.
    /// A name matches whole words, case-insensitively. O(candidates x length of words).
    public static func ungrantedApps(named words: String, among candidates: [(name: String, bundleID: String)], granted: (String) -> Bool, limit: Int = 4) -> [String] {
        func padded(_ text: String) -> String { " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " " }
        let said = padded(words)
        let names = Set(candidates.filter { said.contains(padded($0.name)) && !granted($0.bundleID) }.map { $0.name })
        return Array(names.sorted().prefix(limit))
    }
}

private extension Array {
    /// The first index whose element does not satisfy `before`; elements before it must all satisfy it. O(log n).
    func partitionPoint(_ before: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high { let mid = (low + high) / 2; if before(self[mid]) { low = mid + 1 } else { high = mid } }
        return low
    }
}
