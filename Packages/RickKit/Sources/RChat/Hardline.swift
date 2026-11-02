import Foundation

/// Commands no approval can unlock. They are checked before any policy or prompt.
enum Hardline {
    private static let tools: Set<String> = ["shell", "computer", "mcp"]
    private static let patterns: [(reason: String, regex: NSRegularExpression)] = [
        ("deleting the whole disk or home folder", #"\brm\s+(?:-[a-zA-Z]*\s+)*(?:/|~|\$HOME|/\*|~/\*)(?:\s|$)"#),
        ("running as root", #"(?:^|[\s;&|(])sudo\b"#),
        ("erasing or formatting a disk", #"\b(?:mkfs(?:\.\w+)?|newfs\w*|diskutil\s+(?:erase|partition|zero|secure))"#),
        ("writing to a raw disk", #"\bdd\b[^\n]*\bof=/dev/(?:r?disk|sd)"#),
        ("a fork bomb", #":\(\)\s*\{\s*:\s*\|\s*:"#),
        ("piping a download into a shell", #"\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b"#),
        ("changing system integrity protection", #"\bcsrutil\b"#),
        ("reading keychain secrets", #"\bsecurity\s+(?:dump-keychain|find-(?:generic|internet)-password\b[^\n]*\s-[a-z]*[wg])"#),
        ("recursively opening up permissions on the root", #"\bch(?:mod|own)\s+-R\s+[^\n]*\s/(?:\s|$)"#)
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive])) }

    /// Why this request is out of bounds, or nil. Only tools that run arbitrary commands are scanned.
    static func violation(tool: String, text: String) -> String? {
        guard tools.contains(tool) else { return nil }
        let whole = NSRange(text.startIndex..., in: text)
        return patterns.first { $0.regex.firstMatch(in: text, range: whole) != nil }?.reason
    }
}
