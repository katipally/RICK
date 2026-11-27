import Foundation
import Testing

/// Views outside RDesign take their colors, fonts, spacing, radii, durations and frame sizes from its tokens. The literals still there are listed in
/// TokenLintAllowlist.txt, one per match, as path, rule and the trimmed source line. A literal not on the list fails, and so does a listed one
/// that is gone, so the list only shrinks. One pass over about 450 source files, a few tenths of a second, once per test run.
@Suite struct TokenLintTests {
    struct Finding: Hashable {
        let path: String
        let rule: String
        let line: String
    }

    private struct Rule {
        let name: String
        let regex: NSRegularExpression
        /// The first capture group is a number, and 0 is no design value, so it passes.
        var zeroPasses = false
    }

    private static let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    private static let root = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let scanned = ["App", "Shared", "iOS", "Packages/RickKit/Sources/RComputer/Board"]
    private static let vendored = "iOS/Vendor/"

    private static func rules() throws -> [Rule] {
        let number = #"(-?\d+(?:\.\d+)?)"#
        let hues = "red|orange|yellow|green|blue|purple|pink|gray|white|black"
        return [
            Rule(name: "color", regex: try NSRegularExpression(pattern: #"\bColor\.(?:\#(hues)|primary|secondary|cyan|mint|teal|indigo|brown)\b"#)),
            Rule(name: "color-init", regex: try NSRegularExpression(pattern: #"\b(?:Color|NSColor)\((?:\.sRGB,\s*)?(?:white|red|hue|srgbRed|calibratedRed|calibratedWhite|deviceRed|deviceWhite):"#)),
            Rule(name: "nscolor", regex: try NSRegularExpression(pattern: #"\bNSColor\.(?:\#(hues)|labelColor|secondaryLabelColor|tertiaryLabelColor|systemRed|systemOrange|systemYellow|systemGreen|systemBlue|systemPurple|systemGray)\b"#)),
            Rule(name: "style", regex: try NSRegularExpression(pattern: #"\.(?:foregroundStyle|foregroundColor|fill|stroke|strokeBorder|background|tint|shadow)\(\s*(?:color:\s*)?\.(?:primary|secondary|tertiary|quaternary|quinary|\#(hues))\b"#)),
            Rule(name: "fixed-font", regex: try NSRegularExpression(pattern: #"\.system\(size:|SystemFont\(ofSize:|systemFont\(ofSize:"#)),
            Rule(name: "text-style", regex: try NSRegularExpression(pattern: #"\.font\(\s*(?:\.system\(\s*)?\.(?:largeTitle|title|title2|title3|headline|subheadline|body|callout|footnote|caption|caption2)\b"#)),
            Rule(name: "padding", regex: try NSRegularExpression(pattern: #"\.padding\(\s*(?:\.[A-Za-z]+\s*,\s*|\[[^\]]*\]\s*,\s*)?\#(number)\s*\)"#), zeroPasses: true),
            Rule(name: "spacing", regex: try NSRegularExpression(pattern: #"\bspacing:\s*\#(number)\b"#), zeroPasses: true),
            Rule(name: "radius", regex: try NSRegularExpression(pattern: #"\b(?:cornerRadius|radius):\s*\#(number)\b"#), zeroPasses: true),
            Rule(name: "duration", regex: try NSRegularExpression(pattern: #"\b(?:duration|response):\s*\d|\.delay\(\s*\d"#)),
            // The first sized argument of a `.frame(...)`, through one level of nested parentheses such as `max(a, b)`.
            Rule(name: "frame", regex: try NSRegularExpression(pattern: #"\.frame\((?:[^()]|\([^()]*\))*?\b(?:width|height|minWidth|maxWidth|minHeight|maxHeight|idealWidth|idealHeight):\s*\#(number)\b"#), zeroPasses: true),
        ]
    }

    /// Every match in the scanned sources, comment lines skipped. O(lines x rules).
    static func findings() throws -> [Finding] {
        let rules = try rules()
        var found: [Finding] = []
        for folder in scanned {
            let base = root.appending(path: folder)
            let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            for file in files.sorted(by: { $0.path < $1.path }) {
                let path = String(file.path.dropFirst(root.path.count + 1))
                guard !path.hasPrefix(vendored) else { continue }
                for raw in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    guard !line.hasPrefix("//") else { continue }
                    let range = NSRange(line.startIndex..., in: line)
                    for rule in rules {
                        for match in rule.regex.matches(in: line, range: range) {
                            if rule.zeroPasses, let number = Range(match.range(at: 1), in: line).flatMap({ Double(line[$0]) }), number == 0 { continue }
                            found.append(Finding(path: path, rule: rule.name, line: line))
                        }
                    }
                }
            }
        }
        return found
    }

    static func allowed() throws -> [Finding: Int] {
        let text = try String(contentsOf: here.appending(path: "TokenLintAllowlist.txt"), encoding: .utf8)
        var counts: [Finding: Int] = [:]
        for entry in text.split(separator: "\n") where !entry.hasPrefix("#") {
            let parts = entry.split(separator: "\t", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { continue }
            counts[Finding(path: parts[0], rule: parts[1], line: parts[2]), default: 0] += 1
        }
        return counts
    }

    @Test func viewsUseDesignTokens() throws {
        var left = try Self.allowed()
        var added: [Finding] = []
        for finding in try Self.findings() {
            if let count = left[finding], count > 0 { left[finding] = count - 1 } else { added.append(finding) }
        }
        let stale = left.filter { $0.value > 0 }.keys.sorted { ($0.path, $0.line) < ($1.path, $1.line) }
        #expect(added.isEmpty, Comment(rawValue: "Use an RDesign token (docs/design-system.md):\n" + added.map { "\($0.path) [\($0.rule)] \($0.line)" }.joined(separator: "\n")))
        #expect(stale.isEmpty, Comment(rawValue: "Fixed, so take these off TokenLintAllowlist.txt:\n" + stale.map { "\($0.path)\t\($0.rule)\t\($0.line)" }.joined(separator: "\n")))
    }
}
