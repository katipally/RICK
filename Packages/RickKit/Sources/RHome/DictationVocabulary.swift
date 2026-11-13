import Foundation

/// Words that bias speech recognition: the person's dictionary first, then proper nouns and unusual words from the field, the window title and recent dictations.
/// Everything here is untrusted text that only reaches the recognizer, never a prompt. The recent terms live in memory and are never written out.
public struct DictationVocabulary: Sendable, Equatable {
    /// The recognizer is given at most this many terms in all.
    public static let maxTerms = 100
    /// Most recent dictations whose terms are kept.
    public static let maxRecent = 10
    /// Characters scanned per source, counted back from the end, so a huge field costs a bounded amount.
    public static let maxScan = 2_000
    /// Most terms taken from one source, so no single source crowds out the rest.
    static let maxPerSource = 30
    static let maxTermLength = 40

    private var recent: [[String]] = []

    public init() {}

    /// Keeps the terms of a dictation that was typed, dropping the oldest past `maxRecent`.
    public mutating func remember(_ text: String) {
        let found = Self.terms(in: text)
        guard !found.isEmpty else { return }
        recent.append(found)
        if recent.count > Self.maxRecent { recent.removeFirst(recent.count - Self.maxRecent) }
    }

    public mutating func forget() { recent = [] }

    /// Dictionary words, then the field's terms, the title's, and the recent dictations' newest first, without repeats (ignoring case), at most `maxTerms`.
    public func merged(dictionary: [String], fieldText: String?, windowTitle: String?) -> [String] {
        let sources = [dictionary, fieldText.map { Self.terms(in: $0) } ?? [], windowTitle.map { Self.terms(in: $0, titleCase: true) } ?? []] + recent.reversed()
        var seen = Set<String>()
        var result: [String] = []
        for term in sources.joined() where result.count < Self.maxTerms {
            let key = term.lowercased()
            if !term.isEmpty, seen.insert(key).inserted { result.append(term) }
        }
        return result
    }

    /// Proper nouns (a capital that does not start a sentence), camelCase, acronyms, and words with digits or underscores, best first: most often, then nearest the end.
    /// `titleCase` treats every capital as a proper noun, for titles. O(n + k log k) for n scanned characters and k distinct candidates.
    public static func terms(in text: String, titleCase: Bool = false) -> [String] {
        var counts: [String: (term: String, count: Int, last: Int)] = [:]
        var token = ""
        var tokenStart = 0
        var position = 0
        var startsSentence = true
        func flush() {
            defer { token = ""; startsSentence = false }
            guard token.count >= 3, token.count <= maxTermLength, isCandidate(token, startsSentence: startsSentence && !titleCase) else { return }
            let key = token.lowercased()
            counts[key] = (counts[key]?.term ?? token, (counts[key]?.count ?? 0) + 1, tokenStart)
        }
        for character in text.suffix(maxScan) {
            if character.isLetter || character.isNumber || character == "_" || (character == "'" || character == "’") && !token.isEmpty {
                if token.isEmpty { tokenStart = position }
                token.append(character)
            } else {
                if !token.isEmpty { flush() }
                if ".!?:\n。！？".contains(character) { startsSentence = true }
            }
            position += 1
        }
        if !token.isEmpty { flush() }
        return counts.values.sorted { ($0.count, $0.last) > ($1.count, $1.last) }.prefix(maxPerSource).map(\.term)
    }

    private static func isCandidate(_ word: String, startsSentence: Bool) -> Bool {
        let letters = word.filter(\.isLetter)
        guard let first = word.first else { return false }
        if word.contains("_") || (!letters.isEmpty && word.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber }) { return true }
        let capitals = letters.filter(\.isUppercase).count
        if capitals >= 2 { return true }
        return capitals == 1 && first.isUppercase && !startsSentence
    }
}
