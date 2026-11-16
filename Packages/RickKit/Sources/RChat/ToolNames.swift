import Foundation

/// What a model is told when it calls a tool that does not exist.
package enum ToolNames {
    /// How many near names an error lists.
    static let suggestions = 3

    /// The tool error for `name`. A blank name is usually tool-call syntax echoed from data, so it gets a terse refusal that does not list the tools.
    package static func unknown(_ name: String, among valid: [String]) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Tool call rejected: the tool name was empty. Call a tool by its name, or reply in plain text." }
        let near = closest(to: name, among: valid)
        return "There is no tool named \(name)." + (near.isEmpty ? "" : " Closest tools: \(near.joined(separator: ", ")).")
    }

    /// The `suggestions` names nearest `name`, best first: a name that contains the other or shares its separators-free spelling, then the fewest edits. O(valid x length^2).
    package static func closest(to name: String, among valid: [String]) -> [String] {
        let wanted = squashed(name)
        let ranked = valid.map { candidate -> (name: String, distance: Int) in
            let have = squashed(candidate)
            return (candidate, !wanted.isEmpty && (have.contains(wanted) || wanted.contains(have)) ? 0 : edits(wanted, have))
        }
        return ranked.sorted { ($0.distance, $0.name) < ($1.distance, $1.name) }.prefix(suggestions).map(\.name)
    }

    private static func squashed(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Levenshtein distance with two rows.
    private static func edits(_ a: String, _ b: String) -> Int {
        let (a, b) = (Array(a), Array(b))
        var row = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, right) in b.enumerated() {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, diagonal + (left == right ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }
}
