import Foundation

/// The person's own spellings applied to dictated text, and the words they fixed by hand afterwards.
public enum DictionaryCorrector {
    /// Entries of more words than this are never matched across words.
    public static let maxEntryWords = 3
    /// Most tokens compared when looking for corrections, so a long field costs a bounded amount.
    public static let learnLimit = 400

    /// `text` with each near-miss of an entry replaced by the entry. Words match ignoring case, accents and spaces ("read me" is "ReadMe"),
    /// with one slip allowed from 5 letters and two from 8. Shorter entries match only exactly, so "rock" is never turned into "Rick".
    /// O(tokens * entries * length^2).
    public static func correct(_ text: String, using entries: [String]) -> String {
        let candidates = entries.compactMap { entry -> (entry: String, folded: String)? in
            (1...maxEntryWords).contains(tokens(in: entry).count) ? (entry, fold(entry)) : nil
        }
        guard !candidates.isEmpty else { return text }
        let spans = tokens(in: text)
        var result = "", cursor = text.startIndex, index = 0
        while index < spans.count {
            // Closest spelling wins, longer window on a tie. A window is dropped when one fewer edge word fits the entry as well, so "to kubernetes" never swallows the "to".
            let start = index
            let hit = (1...maxEntryWords).compactMap { size -> (entry: String, words: Int, cost: Int)? in
                guard start + size <= spans.count else { return nil }
                func heard(_ from: Int, _ to: Int) -> String { fold(String(text[spans[from].lowerBound..<spans[to].upperBound])) }
                return candidates.compactMap { candidate -> (String, Int, Int)? in
                    guard let best = cost(heard(start, start + size - 1), candidate.folded) else { return nil }
                    let trimmed = size > 1 ? [heard(start + 1, start + size - 1), heard(start, start + size - 2)].compactMap { cost($0, candidate.folded) } : []
                    return trimmed.contains { $0 <= best } ? nil : (candidate.entry, size, best)
                }.min { $0.2 < $1.2 }
            }.min { ($0.cost, -$0.words) < ($1.cost, -$1.words) }
            guard let hit else { index += 1; continue }
            let end = spans[index + hit.words - 1].upperBound
            result += text[cursor..<spans[index].lowerBound] + hit.entry
            cursor = end
            index += hit.words
        }
        return result + text[cursor...]
    }

    /// Words the person typed over the dictated ones: a word of `after` that is not in `inserted` and sits close to a word of `inserted` that is gone from `after`.
    /// Skips what `known` already has. At most three, so a rewrite is not mistaken for a spelling fix.
    public static func learned(inserted: String, after: String, known: [String]) -> [String] {
        let said = tokens(in: inserted).prefix(learnLimit).map { String(inserted[$0]) }
        let now = tokens(in: after).prefix(learnLimit).map { String(after[$0]) }
        let (saidFolded, nowFolded, knownFolded) = (Set(said.map(fold)), Set(now.map(fold)), Set(known.map(fold)))
        var found: [String] = []
        for word in said where !nowFolded.contains(fold(word)) && word.count >= 3 {
            let near = now.first { candidate in
                let folded = fold(candidate)
                return candidate.count >= 3 && !saidFolded.contains(folded) && !knownFolded.contains(folded) && !found.contains(candidate)
                    && distance(fold(word), folded, limit: max(2, word.count / 2)) != nil
            }
            if let near { found.append(near) }
        }
        return Array(found.prefix(3))
    }

    private static func cost(_ heard: String, _ target: String) -> Int? {
        distance(heard, target, limit: target.count < 5 ? 0 : target.count < 8 ? 1 : 2)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    private static func tokens(in text: String) -> [Range<String.Index>] {
        var spans: [Range<String.Index>] = []
        var start: String.Index?
        for index in text.indices {
            let inside = text[index].isLetter || text[index].isNumber || (start != nil && (text[index] == "'" || text[index] == "’"))
            if inside { start = start ?? index }
            else if let begin = start { spans.append(begin..<index); start = nil }
        }
        if let begin = start { spans.append(begin..<text.endIndex) }
        return spans
    }

    /// Edit distance, or nil once it exceeds `limit`. O(limit * length) in practice.
    private static func distance(_ a: String, _ b: String, limit: Int) -> Int? {
        let (a, b) = (Array(a), Array(b))
        guard abs(a.count - b.count) <= limit else { return nil }
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where i <= a.count {
            var previous = row[0]
            row[0] = i
            for j in 1...max(b.count, 1) where j <= b.count {
                let held = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = held
            }
            if row.min()! > limit { return nil }
        }
        return row[b.count] <= limit ? row[b.count] : nil
    }
}
