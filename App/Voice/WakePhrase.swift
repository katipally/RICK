import Foundation

/// "Hey Rick" and "OK Rick", spoken at the start of an utterance. Matching is on words, so it costs O(n) in the length of the text and never looks past the first three words.
enum WakePhrase {
    /// Words that can open the phrase.
    private static let greetings: Set<String> = ["hey", "ok", "okay"]
    /// The name as the speech model may spell it: whole, or with one letter dropped. A longer word (Ricky, Ricky's, brick, trick) is another word.
    private static let names: Set<String> = ["rick", "rik", "ric"]
    /// Handed to the speech model so it prefers these spellings.
    static let hints = ["Rick", "Hey Rick", "OK Rick"]
    private static let scanned = 3

    /// What followed the phrase, with its wording and punctuation kept and the separator trimmed, or nil when the phrase was not said. Empty when nothing followed it.
    /// The phrase may start at the first or second word, so "um hey rick" counts. The name alone does not.
    static func match(in text: String) -> String? {
        let found = words(in: text)
        for first in 0 ... 1 where first + 1 < found.count {
            guard greetings.contains(found[first].word), names.contains(found[first + 1].word) else { continue }
            return String(text[found[first + 1].end...].drop(while: { !$0.isLetter && !$0.isNumber })).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// The first words, lowercased and stripped to letters and digits, each with where it ends in `text`.
    private static func words(in text: String) -> [(word: String, end: String.Index)] {
        var found: [(word: String, end: String.Index)] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex, found.count < scanned {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" || character == "\u{2019}" { start = start ?? index }
            else if let begun = start {
                found.append((fold(text[begun ..< index]), index))
                start = nil
            }
            index = text.index(after: index)
        }
        if let begun = start, found.count < scanned { found.append((fold(text[begun...]), text.endIndex)) }
        return found
    }

    private static func fold(_ word: Substring) -> String { String(word.lowercased().filter { $0.isLetter || $0.isNumber }) }
}
