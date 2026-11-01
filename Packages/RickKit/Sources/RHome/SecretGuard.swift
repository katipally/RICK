import Foundation

/// Spots text that holds a credential, so it is never written to disk as a memory. Leans toward refusing.
public enum SecretGuard {
    private static let patterns: [NSRegularExpression] = [
        #"\b(?:sk|pk|rk)[-_][A-Za-z0-9_\-]{16,}"#,
        #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_\-]{20,}|hf_[A-Za-z0-9]{20,})"#,
        #"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#,
        #"\b(?:AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,})"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
        #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#,
        #"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/\-]{16,}"#,
        #"://[^/\s:@]+:[^/\s@]+@"#,
        #"(?i)\b(?:pass(?:word|code|phrase|wd)?|pwd|secret|token|api[ _\-]?key|private[ _\-]?key|credentials?|pin|cvv|ssn)\b\s*(?:is|are|was|=|:|->)\s*\S+"#
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func looksSecret(_ text: String) -> Bool {
        let whole = NSRange(text.startIndex..., in: text)
        if patterns.contains(where: { $0.firstMatch(in: text, range: whole) != nil }) { return true }
        return text.split(whereSeparator: \.isWhitespace).contains(where: isOpaqueToken) || hasCardNumber(text)
    }

    /// A long unbroken run of letters and digits, which in prose is almost always a key.
    private static func isOpaqueToken(_ word: Substring) -> Bool {
        let token = word.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "_-+=")))
        return token.count >= 24
            && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-+=".contains($0)) }
            && token.contains { $0.isNumber } && token.contains { $0.isLetter }
    }

    private static func hasCardNumber(_ text: String) -> Bool {
        var run: [Int] = []
        var separators = 0
        func isCard() -> Bool { (13...19).contains(run.count) && luhn(run) }
        for character in text + "." {
            if let digit = character.wholeNumberValue, character.isASCII { run.append(digit); separators = 0 }
            else if (character == " " || character == "-") && !run.isEmpty && separators == 0 { separators = 1 }
            else { if isCard() { return true }; run = []; separators = 0 }
        }
        return false
    }

    private static func luhn(_ digits: [Int]) -> Bool {
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let doubled = item.offset.isMultiple(of: 2) ? item.element : item.element * 2
            return total + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum % 10 == 0
    }
}
