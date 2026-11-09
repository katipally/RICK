import Foundation
import RHome

/// Blanks personal and secret strings in screen text before it is stored or indexed. Pixels are not touched.
struct Redactor: Sendable {
    static let mask = "[redacted]"

    var redactEmails: Bool

    private static let privateKeyBlock = NSRegularExpression.constant(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#)
    private static let urlCredentials = NSRegularExpression.constant(#"(?<=://)[^/\s:@]+:[^/\s@]+(?=@)"#)
    private static let bearer = NSRegularExpression.constant(#"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/\-]{16,}=*"#)
    private static let ssn = NSRegularExpression.constant(#"\b(?!000|666|9\d\d)\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"#)
    private static let digitRun = NSRegularExpression.constant(#"\b\d+(?:[ -]\d+)*\b"#)
    private static let cardLengths = 13...19
    private static let email = NSRegularExpression.constant(#"(?i)\b[A-Z0-9._%+\-]+@[A-Z0-9\-]+(?:\.[A-Z0-9\-]+)*\.[A-Z]{2,}\b"#)

    /// Each pattern is one linear pass, so this is O(text length * patterns).
    func redact(_ text: String) -> String {
        var result = text
        for pattern in [Self.privateKeyBlock, Self.urlCredentials, Self.bearer] + SecretGuard.keyShapes + [Self.ssn] { result = Self.replace(pattern, in: result) }
        result = Self.maskCards(in: result)
        return redactEmails ? Self.replace(Self.email, in: result) : result
    }

    /// What a page address may keep: scheme, host, port and path. Userinfo, query and fragment carry tokens, codes and reset links.
    /// Nil when it does not parse, so an address that cannot be vetted is not stored.
    func redact(url raw: String) -> String? {
        guard var parts = URLComponents(string: raw) else { return nil }
        (parts.user, parts.password, parts.query, parts.fragment) = (nil, nil, nil, nil)
        return parts.string.map(redact)
    }

    /// Masks every Luhn-valid card number. A card can follow other numbers ("Item 7 4111 1111 1111 1111"), so each digit group starts a
    /// window of 13 to 19 digits; overlapping valid windows are masked together. O(digit groups * 19).
    private static func maskCards(in text: String) -> String {
        var hits: [Range<String.Index>] = []
        for match in digitRun.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let groups = text[range].split { $0 == " " || $0 == "-" }
            for start in groups.indices {
                var digits: [Int] = []
                for end in groups.indices[start...] {
                    digits += groups[end].compactMap(\.wholeNumberValue)
                    if digits.count > cardLengths.upperBound { break }
                    guard cardLengths.contains(digits.count), SecretGuard.luhn(digits) else { continue }
                    let hit = groups[start].startIndex..<groups[end].endIndex
                    if let last = hits.last, hit.lowerBound < last.upperBound { hits[hits.count - 1] = last.lowerBound..<max(last.upperBound, hit.upperBound) }
                    else { hits.append(hit) }
                }
            }
        }
        var result = "", cursor = text.startIndex
        for hit in hits {
            result += text[cursor..<hit.lowerBound] + mask
            cursor = hit.upperBound
        }
        return result + text[cursor...]
    }

    /// Replaces every match with the mask. Replaces from the end, so earlier ranges stay valid.
    private static func replace(_ pattern: NSRegularExpression, in text: String) -> String {
        var result = text
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: mask)
        }
        return result
    }
}
