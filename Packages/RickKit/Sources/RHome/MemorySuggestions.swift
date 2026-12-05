import Foundation
import NaturalLanguage

/// A durable fact worth offering to remember, with the user's own words that support it, and what saving it would do.
public struct MemorySuggestion: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let fact: String
    public let source: String
    public var kind: MemoryKind = .fact
    public var status: MemoryStatus = .confirmed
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

    public init(fact: String, source: String, kind: MemoryKind = .fact, status: MemoryStatus = .confirmed, on: String? = nil, until: String? = nil, replacing: String? = nil,
                archives: [String] = [], reason: MemoryArchiveReason = .superseded, about: String? = nil, did: String? = nil, writer: MemoryWriter? = nil) {
        self.fact = fact; self.source = source; self.kind = kind; self.status = status; self.on = on; self.until = until; self.replacing = replacing
        self.archives = archives; self.reason = reason; self.about = about; self.did = did; self.writer = writer
    }
}

/// The checks a fact a model proposed must pass before it is offered or saved: whether it needs the person's say, rests on their words, and is already known.
public enum MemorySuggestions {
    /// A longer message is taken as pasted, and the reflect pass leaves it out.
    public static let maxCharacters = 1_200
    public static let groundedShare = 0.6
    static let knownShare = 0.75

    /// Health, money, legal, belief, ID numbers, and private details of other people: a fact like this is never saved without asking, however it was found.
    private static let askFirstShape = NSRegularExpression.constant(#"(?i)\b(?:health|medical|medication|medicine|prescri\w*|diagnos\w*|therap\w*|psychiatr\w*|depress\w*|anxi\w*|allerg\w*|cancer|diabet\w*|pregnan\w*|surgery|disabilit\w*|illness|disease|disorder|hiv|salary|income|debt|loan|mortgage|bank|credit|taxes|savings|net worth|lawsuit|lawyer|attorney|court|divorc\w*|custody|arrest\w*|convict\w*|visa|immigra\w*|religio\w*|politic\w*|sexual\w*|gay|lesbian|ssn|passport)\b|\$\s?\d"#)
    /// Where the person lives, their birthday, their own email or phone: saved when they said it outright, but kept out of what is always in mind and away from a model off this device unless pinned.
    private static let personalShape = NSRegularExpression.constant(#"(?i)\b(?:address|apartment|zip ?code|postcode|birthday|born|phone|email)\b|\blives? (?:at|in|near)\b|\bhome is\b|\b\d{1,5}\s+\w+\s+(?:street|st|avenue|ave|road|rd|lane|ln|drive|dr|blvd)\b"#)
    private static let fillers: Set<String> = ["the", "user", "users", "said", "that", "this", "with", "from", "have", "they", "their", "which", "also"]

    /// Whether the fact touches a category that is not low-stakes, personal details included: it stays out of what is always in mind and away from a model off this device unless pinned.
    /// Matched on the `plain` text without accents, so a full-width, accented or zero-width-split word reads as the plain one. O(length).
    public static func isSensitive(_ fact: String) -> Bool { asksFirst(fact) || personalShape.hasMatch(in: folded(fact)) }

    /// Whether saving the fact needs the person's say even when they said it outright. O(length).
    public static func asksFirst(_ fact: String) -> Bool { askFirstShape.hasMatch(in: folded(fact)) }

    private static func folded(_ text: String) -> String { plain(text).folding(options: .diacriticInsensitive, locale: nil) }

    /// NFKC, without format characters (zero-width spaces and joiners, bidi controls, soft hyphens), for matching only, never for storing. O(length).
    /// Letters that only look alike across scripts, such as a Cyrillic а for a Latin a, stay distinct.
    public static func plain(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter { $0.properties.generalCategory != .format })
        return String(scalars)
    }

    /// Whether at least `share` (by default `groundedShare`) of the fact's content words appear in `words`, so a model's rewrite cannot say what the text did not.
    public static func isGrounded(_ fact: String, in words: String, share needed: Double = groundedShare) -> Bool {
        share(of: fact, in: words) >= needed
    }

    /// Whether a rewrite of `old` rests on `words`: `groundedShare` of the content words it adds are in `words`, and so is every number it adds (an ISO date aside, which is resolved from when
    /// the message was sent). Words it keeps from `old` need no support, so "is 4 years old" can become "is 5 years old" from "Max turned 5". O(length).
    public static func isGrounded(_ fact: String, in words: String, over old: String) -> Bool {
        let numbers = { (text: String) in Set(text.replacingOccurrences(of: #"\d{4}-\d{2}-\d{2}"#, with: " ", options: .regularExpression).split { !$0.isNumber }) }
        guard numbers(fact).subtracting(numbers(old)).isSubset(of: numbers(words)) else { return false }
        let kept = Set(contentWords(old).map(stem))
        let added = contentWords(fact).filter { !kept.contains(stem($0)) }
        return added.isEmpty ? !contentWords(fact).isEmpty : isGrounded(added.joined(separator: " "), in: words)
    }

    /// For a message in another language, which shares no words with the English fact written from it: every name, number, address or link in the fact (a word past the first with a capital,
    /// a digit, `@` or `/`; an ISO date aside) appears in `words` or `old`. Other words cannot be checked across languages, so the caller asks before saving what passes only this way. O(length).
    public static func carriesOver(_ fact: String, from words: String, over old: String = "") -> Bool {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(words)
        guard let language = recognizer.dominantLanguage, language != .english, language != .undetermined else { return false }
        let said = MemoryOps.fold(words + " " + old)
        return fact.split(whereSeparator: \.isWhitespace).dropFirst().allSatisfy { raw in
            let word = raw.trimmingCharacters(in: .punctuationCharacters.union(.symbols)).replacingOccurrences(of: #"['’]s$"#, with: "", options: .regularExpression)
            let specific = word.contains { $0.isUppercase || $0.isNumber || $0 == "@" || $0 == "/" }
            return !specific || word.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil || said.contains(MemoryOps.fold(word))
        }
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
        Terms.of(text).filter { !fillers.contains($0) }
    }

    /// Plurals and endings differ between a message and its rewrite, so the first five letters stand for the word.
    private static func stem(_ word: String) -> String { String(word.prefix(5)) }

    private static func key(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
}
