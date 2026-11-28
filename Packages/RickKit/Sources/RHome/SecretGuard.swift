import Foundation

/// Spots text that holds a credential, so it is never written to disk as a memory. Leans toward refusing.
public enum SecretGuard {
    /// Words that announce a credential, as a regex alternation. A bare "pass" is not among them, because it is also an ordinary word.
    public static let credentialNouns = #"pwd|secret|token|api[ _\-]?key|private[ _\-]?key|credentials?|pin|cvv|ssn"#
    /// `credentialNouns` and the forms of password ("passwd", "passphrase", or "pass" before an assignment), as a regex alternation.
    public static let credentialCue = "pass(?:word|code|phrase|wd)?|" + credentialNouns

    /// Fixed shapes a key, token or private key has wherever it appears. Source redaction reuses them.
    public static let keyShapes = [
        #"\b(?:sk|pk|rk)[-_][A-Za-z0-9_\-]{16,}"#,
        #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_\-]{20,}|hf_[A-Za-z0-9]{20,})"#,
        #"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#,
        #"\b(?:AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,})"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
        #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#
    ].map { NSRegularExpression.constant($0) }

    /// Shapes that are secret only by what surrounds them: an auth header, a password in a web address, a credential said as `name: value`.
    private static let contextShapes = [
        #"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/\-]{16,}"#,
        #"://[^/\s:@]+:[^/\s@]+@"#,
        #"(?i)\b(?:\#(credentialCue))\b\s*(?:is|are|was|=|:|->)\s*\S+"#,
        #"(?i)(?:key|token|secret|pass(?:word|wd)?|auth|bearer|api|session|credential)\w{0,12}["']?[ \t]{0,4}[:=][ \t]{0,4}["']?(?:(?:bearer|basic)[ \t]+)?\#(uuid)"#
    ].map { NSRegularExpression.constant($0) }

    /// A word of at least this many letters and digits, mixed, is taken for a key.
    static let opaqueTokenLength = 24
    private static let uuid = #"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}"#
    /// A calendar or reminder id: a UUID, with the start time a recurring event adds. Bare it carries no secret, but next to a credential label `contextShapes` still catches it.
    private static let identifier = NSRegularExpression.constant("^" + uuid + #"(?:@\d{1,11})?$"#)
    /// Card numbers run 13 to 19 digits.
    static let cardDigits = 13...19

    /// Matched on the `MemorySuggestions.plain` text, so a full-width or zero-width-split key reads as the plain one.
    public static func looksSecret(_ text: String) -> Bool {
        let text = MemorySuggestions.plain(text)
        return matches(keyShapes, text) || matches(contextShapes, text)
            || text.split(whereSeparator: \.isWhitespace).contains(where: isOpaqueToken) || hasCardNumber(text)
            || rejoined(text).contains { isOpaqueToken(Substring($0)) || matches(keyShapes, $0) }
    }

    /// True for a key, token or private key by its shape alone, which suits file contents where a sentence about a password is no secret.
    public static func containsKeyShape(_ text: String) -> Bool { matches(keyShapes, MemorySuggestions.plain(text)) }

    private static func matches(_ shapes: [NSRegularExpression], _ text: String) -> Bool {
        shapes.contains { $0.hasMatch(in: text) }
    }

    /// A long unbroken run of letters and digits, which in prose is almost always a key.
    private static func isOpaqueToken(_ word: Substring) -> Bool {
        let token = word.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "_-+=")))
        return token.count >= opaqueTokenLength && !identifier.hasMatch(in: token)
            && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-+=".contains($0)) }
            && token.contains { $0.isNumber } && token.contains { $0.isLetter }
    }

    /// A key shown in groups ("AB12 CD34 EF56 ...") or wrapped onto lines, joined back: a run of chunks split by one space or newline, each only key characters, every chunk but
    /// the last as long as the first, that length 4 to `opaqueTokenLength` - 1 (a longer chunk is judged alone). Prose seldom has six same-length words in a row that mix letters
    /// and digits, which `isOpaqueToken` still requires of the joined run. O(length).
    private static func rejoined(_ text: String) -> [String] {
        var runs: [String] = [], run: [Substring] = []
        func close() { if run.count > 1 { runs.append(run.joined()) }; run = [] }
        for chunk in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == " " || $0.isNewline }) {
            guard !chunk.isEmpty, chunk.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-+=".contains($0)) }) else { close(); continue }
            if let first = run.first, let last = run.last, last.count == first.count, chunk.count <= first.count { run.append(chunk); continue }
            close()
            if (4..<opaqueTokenLength).contains(chunk.count) { run = [chunk] }
        }
        close()
        return runs
    }

    private static func hasCardNumber(_ text: String) -> Bool {
        var run: [Int] = []
        var separators = 0
        func isCard() -> Bool { cardDigits.contains(run.count) && luhn(run) }
        for character in text + "." {
            if let digit = character.wholeNumberValue, character.unicodeScalars.first?.properties.numericType == .decimal { run.append(digit); separators = 0 }
            else if (character == " " || character == "-") && !run.isEmpty && separators == 0 { separators = 1 }
            else { if isCard() { return true }; run = []; separators = 0 }
        }
        return false
    }

    /// Whether `digits` pass the Luhn checksum that card numbers carry.
    public static func luhn(_ digits: [Int]) -> Bool {
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let doubled = item.offset.isMultiple(of: 2) ? item.element : item.element * 2
            return total + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum % 10 == 0
    }
}
