import Foundation

/// Content terms of a text in any script, for matching facts and promises by shared words.
enum Terms {
    /// Lowercase words of letters and digits at least `minimum` long, plus a bigram for each pair of neighbours in a script written without spaces
    /// (Chinese, Japanese kana, Thai, Lao, Khmer, Myanmar), where a "word" would otherwise be a whole sentence. A lone character of such a script stays as it is. O(length).
    static func of(_ text: String, minimum: Int = 3) -> [String] {
        var terms: [String] = [], word = "", run: [Character] = []
        func endWord() { if word.count >= minimum { terms.append(word) }; word = "" }
        func endRun() {
            if run.count == 1 { terms.append(String(run[0])) }
            else if run.count > 1 { terms += zip(run, run.dropFirst()).map { String($0) + String($1) } }
            run = []
        }
        for character in text.lowercased() {
            if isUnspaced(character) { endWord(); run.append(character) }
            else if character.isLetter || character.isNumber { endRun(); word.append(character) }
            else { endWord(); endRun() }
        }
        endWord(); endRun()
        return terms
    }

    private static let unspaced: [ClosedRange<UInt32>] = [
        0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2FA1F, 0xF900...0xFAFF, // Han
        0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F, // Hiragana, Katakana, half-width Katakana
        0x0E00...0x0EFF, 0x1780...0x17FF, 0x1000...0x109F, // Thai and Lao, Khmer, Myanmar
    ]

    private static func isUnspaced(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value, scalar >= 0x0E00 else { return false }
        return unspaced.contains { $0.contains(scalar) }
    }
}

/// How many facts hold each term, kept as facts are saved, edited and removed so a search weighs a term by how rare it is without reading the store.
/// A term every fact has says nothing; one in a few facts says a lot. O(terms of one fact) per change, O(query terms) per weight.
struct Lexicon {
    private var held: [String: Set<String>] = [:]
    private var counts: [String: Int] = [:]

    init() {}
    /// O(total terms), for a set of facts that is not kept up to date.
    init(_ facts: [MemoryFact]) { for fact in facts { put(fact) } }

    mutating func put(_ fact: MemoryFact) {
        remove(fact.id)
        let terms = MemoryStore.terms(of: fact.text)
        held[fact.id] = terms
        for term in terms { counts[term, default: 0] += 1 }
    }

    mutating func remove(_ id: String) {
        guard let terms = held.removeValue(forKey: id) else { return }
        for term in terms {
            if let count = counts[term], count > 1 { counts[term] = count - 1 } else { counts[term] = nil }
        }
    }

    /// Each distinct term of `query` with its weight: the Robertson-Sparck Jones form `ln(1 + (N - n + 0.5) / (n + 0.5))`, which stays above zero.
    func weights(of query: String) -> [String: Double] {
        let total = Double(held.count)
        return MemoryStore.terms(of: query).reduce(into: [:]) { weights, term in
            let have = Double(counts[term] ?? 0)
            weights[term] = log(1 + (total - have + 0.5) / (have + 0.5))
        }
    }

    /// The summed weight of the query terms this fact holds. O(query terms).
    func score(_ fact: MemoryFact, _ weights: [String: Double]) -> Double {
        let terms = held[fact.id] ?? MemoryStore.terms(of: fact.text)
        return weights.reduce(0) { terms.contains($1.key) ? $0 + $1.value : $0 }
    }
}
