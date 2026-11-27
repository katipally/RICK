import Foundation

/// A durable fact worth offering to remember, with the user's own words that support it, and what saving it would do.
public struct MemorySuggestion: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let fact: String
    public let source: String
    public var kind: MemoryKind = .fact
    public var status: MemoryStatus = .stated
    public var on: String?
    public var until: String?
    /// The fact this one replaces, archived once it is saved.
    public var replacing: String?
    /// Ids archived when the person says Yes (the other half of a merge, or the fact a pure archive retires).
    public var archives: [String] = []
    public var reason: MemoryArchiveReason = .superseded
    /// For an archive proposal (`fact` empty): the text of the fact it retires, which the chip shows.
    public var about: String? = nil
    public var did: String? = nil
    public var writer: MemoryWriter? = nil

    public init(fact: String, source: String, kind: MemoryKind = .fact, status: MemoryStatus = .stated, on: String? = nil, until: String? = nil, replacing: String? = nil,
                archives: [String] = [], reason: MemoryArchiveReason = .superseded, about: String? = nil, did: String? = nil, writer: MemoryWriter? = nil) {
        self.fact = fact; self.source = source; self.kind = kind; self.status = status; self.on = on; self.until = until; self.replacing = replacing
        self.archives = archives; self.reason = reason; self.about = about; self.did = did; self.writer = writer
    }
}

/// The checks a fact a model proposed must pass before it is offered or saved: whether it needs the person's say, rests on their words, and is already known.
public enum MemorySuggestions {
    /// A longer message is taken as pasted, and the reflect pass leaves it out.
    public static let maxCharacters = 1_200
    static let groundedShare = 0.6
    static let knownShare = 0.75

    /// Health, money, legal, belief, home location, and private details of other people: a fact like this is never saved without asking, however it was found.
    private static let sensitiveShape = NSRegularExpression.constant(#"(?i)\b(?:health|medical|medication|medicine|prescri\w*|diagnos\w*|therap\w*|psychiatr\w*|depress\w*|anxi\w*|allerg\w*|cancer|diabet\w*|pregnan\w*|surgery|disabilit\w*|illness|disease|disorder|hiv|salary|income|debt|loan|mortgage|bank|credit|taxes|savings|net worth|lawsuit|lawyer|attorney|court|divorc\w*|custody|arrest\w*|convict\w*|visa|immigra\w*|religio\w*|politic\w*|sexual\w*|gay|lesbian|address|apartment|zip ?code|postcode|ssn|passport|birthday|born|phone|email)\b|\blives? (?:at|in|near)\b|\bhome is\b|\$\s?\d|\b\d{1,5}\s+\w+\s+(?:street|st|avenue|ave|road|rd|lane|ln|drive|dr|blvd)\b"#)
    private static let fillers: Set<String> = ["the", "user", "users", "said", "that", "this", "with", "from", "have", "they", "their", "which", "also"]

    /// Whether saving this fact needs the person's say, because it touches a category that is not low-stakes. O(length).
    public static func isSensitive(_ fact: String) -> Bool { sensitiveShape.hasMatch(in: fact) }

    /// Whether at least `groundedShare` of the fact's content words appear in `words`, so a model's rewrite cannot say what the text did not.
    public static func isGrounded(_ fact: String, in words: String) -> Bool {
        share(of: fact, in: words) >= groundedShare
    }

    /// Whether one of `facts` already says this: at least `knownShare` of its content words appear in that fact. O(F * W).
    public static func isKnown(_ fact: String, among facts: [MemoryFact]) -> Bool {
        let candidate = key(fact)
        return facts.contains { key($0.text) == candidate || share(of: fact, in: $0.text) >= knownShare }
    }

    /// The fraction of `fact`'s content words found in `words`; 0 when it has none.
    private static func share(of fact: String, in words: String) -> Double {
        let support = contentWords(fact)
        let said = Set(contentWords(words).map(stem))
        return support.isEmpty ? 0 : Double(support.filter { said.contains(stem($0)) }.count) / Double(support.count)
    }

    private static func contentWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 && !fillers.contains($0) }
    }

    /// Plurals and endings differ between a message and its rewrite, so the first five letters stand for the word.
    private static func stem(_ word: String) -> String { String(word.prefix(5)) }

    private static func key(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
}
