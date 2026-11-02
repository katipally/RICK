import Foundation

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
/// Built once per turn; a search costs the postings of the query's words, not the size of the catalog.
public struct CapabilityCatalog: Sendable {
    public let entries: [Capability]
    /// Word to (entry, weight), with `words` as the sorted keys so a prefix is a binary search.
    private let postings: [String: [(entry: Int, weight: Int)]]
    private let words: [String]

    /// O(total words in all entries).
    public init(_ entries: [Capability]) {
        var postings: [String: [(entry: Int, weight: Int)]] = [:]
        for (index, entry) in entries.enumerated() {
            var best: [String: Int] = [:]
            for (text, weight) in [(entry.name, 4), (entry.keywords.joined(separator: " "), 3), (entry.summary, 1)] {
                for word in Self.words(in: text) { best[word] = max(best[word] ?? 0, weight) }
            }
            for (word, weight) in best { postings[word, default: []].append((index, weight)) }
        }
        self.entries = entries; self.postings = postings; words = postings.keys.sorted()
    }

    /// Words that say nothing about which capability is meant, so a query such as "what is on my calendar" does not match a name that contains "on".
    private static let stopWords: Set<String> = ["the", "and", "for", "with", "you", "are", "not", "this", "that", "from", "into", "what", "how", "can", "all", "any", "has", "have", "was", "but", "use", "via", "on", "to", "my", "do", "is", "of", "in", "it", "me", "an", "or"]

    static func words(in text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.compactMap { piece in
            let word = String(piece)
            guard word.count > 1 else { return nil }
            return word.count > 3 && word.hasSuffix("s") ? String(word.dropLast()) : word
        }
    }

    public struct Page: Sendable, Equatable {
        public var matches: [Capability]
        public var total: Int
        public var offset: Int
        public var end: Bool { offset + matches.count >= total }
    }

    /// Entries that share words with `query`, best first; ready ones ahead of blocked ones at equal score. An empty query lists everything ready first.
    /// A word also matches longer words it begins, at half weight. Entries scoring below `minimumScore` are left out; a name or keyword hit scores 6 or 8, a word in the summary 2.
    /// O(postings of the query's words and their prefixes, sorted).
    public func search(_ query: String, kinds: Set<Capability.Kind> = Set(Capability.Kind.allCases), offset: Int = 0, limit: Int = 8, minimumScore: Int = 0) -> Page {
        var score: [Int: Int] = [:]
        let asked = Self.words(in: query).filter { !Self.stopWords.contains($0) }
        for word in asked {
            if let hits = postings[word] { for hit in hits { score[hit.entry, default: 0] += hit.weight * 2 } }
            guard word.count >= 3 else { continue }
            var at = words.partitionPoint { $0 < word }
            while at < words.count, words[at].hasPrefix(word) {
                if words[at] != word, let hits = postings[words[at]] { for hit in hits { score[hit.entry, default: 0] += hit.weight } }
                at += 1
            }
        }
        let candidates = asked.isEmpty ? Array(entries.indices) : Array(score.keys)
        let ranked = candidates.filter { kinds.contains(entries[$0].kind) && score[$0, default: 0] >= minimumScore }.sorted {
            let (a, b) = (entries[$0], entries[$1])
            if score[$0] != score[$1] { return score[$0, default: 0] > score[$1, default: 0] }
            if a.status.isReady != b.status.isReady { return a.status.isReady }
            return (a.name, $0) < (b.name, $1)
        }
        let start = min(max(offset, 0), ranked.count)
        return Page(matches: ranked[start...].prefix(max(limit, 0)).map { entries[$0] }, total: ranked.count, offset: start)
    }

    public func entry(_ kind: Capability.Kind, _ name: String) -> Capability? { entries.first { $0.kind == kind && $0.name == name } }

    /// What is not working right now, for the system prompt, so the model does not promise it. Empty when everything is.
    public func blockedLine(limit: Int = 6, excluding hidden: Set<String> = []) -> String {
        let blocked = entries.filter { !$0.status.isReady && $0.kind != .app && $0.kind != .cli && !hidden.contains($0.name) }
        guard !blocked.isEmpty else { return "" }
        let shown = blocked.prefix(limit).map { "\($0.name) (\($0.status.reason ?? "unavailable"))" }.joined(separator: "; ")
        return "Not working right now: \(shown)\(blocked.count > limit ? "; and \(blocked.count - limit) more" : ""). Say so instead of trying them."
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
