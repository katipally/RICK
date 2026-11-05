import Foundation

/// One `- ` row of the tree markdown: `- [N] AXButton "Save" [actions=[press]]`, indented two spaces per level.
struct MarkdownRow: Sendable, Equatable {
    var indent: Int
    var index: Int?
    /// The row without indentation or its `[N]` index, so a row whose only change is its place compares equal.
    var key: String
    /// Indent, role and identifier or label. Pairs a removed row with the row that replaced it.
    var identity: String
    /// The row as rendered, index included.
    var text: String

    /// O(characters). A line that is not a row continues the row above it, such as an action name with a newline in it.
    static func parse(_ markdown: String) -> [MarkdownRow] {
        var rows: [MarkdownRow] = []
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0.isWhitespace }
            guard trimmed.hasPrefix("- ") else {
                if !rows.isEmpty, !trimmed.isEmpty { rows[rows.count - 1].key += "\n" + line; rows[rows.count - 1].text += "\n" + line }
                continue
            }
            let indent = line.count - trimmed.count
            let rest = trimmed.dropFirst(2)
            var index: Int?
            var after = rest
            if rest.first == "[", let close = rest.firstIndex(of: "]") {
                let digits = rest[rest.index(after: rest.startIndex)..<close]
                if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits) {
                    index = number
                    after = rest[rest.index(after: close)...].drop { $0.isWhitespace }
                }
            }
            rows.append(MarkdownRow(indent: indent, index: index, key: String(after), identity: identity(indent: indent, after: after), text: String(rest)))
        }
        return rows
    }

    private static func identity(indent: Int, after: Substring) -> String {
        let role = after.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        var id: String?
        if let range = after.range(of: "id=") { id = String(after[range.upperBound...].prefix { !$0.isWhitespace && $0 != "]" }) }
        // A quoted string right after the role is the title; after `=` it is the value, which changes and so cannot identify the row.
        var label: String?
        if let space = after.firstIndex(where: \.isWhitespace) {
            let tail = after[space...].drop { $0.isWhitespace }
            if tail.first == "\"" { label = String(tail.dropFirst().prefix { $0 != "\"" }) }
        }
        return "\(indent)|\(role)|\(id ?? label ?? "")"
    }
}

/// A run of unchanged rows whose index moved by the same amount.
struct ReindexRun: Sendable, Equatable {
    var first: Int
    var last: Int
    var shift: Int
}

struct RowDiffReport: Sendable, Equatable {
    static let maxReindexRuns = 20
    /// A diff larger than this share (percent) of the full tree is not worth reading: the caller returns the full tree instead.
    static let maxPercentOfFull = 60

    var added: [MarkdownRow] = []
    var changed: [MarkdownRow] = []
    var removed: [MarkdownRow] = []
    var reindexed: [ReindexRun] = []

    var isEmpty: Bool { added.isEmpty && changed.isEmpty && removed.isEmpty }

    var renderedLength: Int { (added + changed + removed).reduce(0) { $0 + $1.text.utf8.count + 3 } }

    func isTooLarge(comparedWith fullLength: Int) -> Bool { !isEmpty && renderedLength * 100 > fullLength * Self.maxPercentOfFull }

    /// `+` added, `~` changed, `-` removed rows, in the form `RowDiff` reads. Removed ids are the old snapshot's.
    func render(since: String, snapshot: String?, focus: String?) -> String {
        let new = snapshot ?? "the new snapshot"
        guard !isEmpty else {
            let focused = focus.map { "; focused element is \($0)" } ?? ""
            return "no change since \(since)\(focused). Rows and indices are as before; use snapshot_id \(new) in element_tokens (\(new):N)."
        }
        var out = "since \(since): \(added.count) added, \(changed.count) changed, \(removed.count) removed. Use element_tokens \(new):N for + and ~ rows and unchanged rows; - ids are from \(since).\n"
        for row in added { out += "+ \(row.text)\n" }
        for row in changed { out += "~ \(row.text)\n" }
        for row in removed { out += "- \(row.text)\n" }
        for run in reindexed.prefix(Self.maxReindexRuns) {
            out += "reindexed: [\(run.first)-\(run.last)] -> [\(run.first + run.shift)-\(run.last + run.shift)]\n"
        }
        if reindexed.count > Self.maxReindexRuns { out += "reindexed: more shifted ranges not listed; omit since for a fresh index.\n" }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum TreeDiff {
    private struct RowKey: Hashable {
        let indent: Int
        let key: String
    }

    /// Equal rows (same indent and text) are matched first-to-first through a hash table, then the rows left over are paired by identity,
    /// so a row whose value changed reads as `~` and not as a `-` and a `+`. O(old + new) expected; no row is compared with every other.
    /// A row that moved without changing counts as unchanged and shows up in `reindexed`.
    static func compare(old: [MarkdownRow], new: [MarkdownRow]) -> RowDiffReport {
        var queues: [RowKey: [Int]] = [:]
        for (position, row) in old.enumerated() { queues[RowKey(indent: row.indent, key: row.key), default: []].append(position) }
        var taken: [RowKey: Int] = [:]
        var matchOf = [Int?](repeating: nil, count: new.count)
        var oldUsed = [Bool](repeating: false, count: old.count)
        for (position, row) in new.enumerated() {
            let key = RowKey(indent: row.indent, key: row.key)
            guard let queue = queues[key] else { continue }
            let next = taken[key, default: 0]
            guard next < queue.count else { continue }
            matchOf[position] = queue[next]
            oldUsed[queue[next]] = true
            taken[key] = next + 1
        }

        var candidates: [String: [Int]] = [:]
        for (position, row) in old.enumerated() where !oldUsed[position] { candidates[row.identity, default: []].append(position) }
        var claimed: [String: Int] = [:]
        var replaced = [Bool](repeating: false, count: old.count)
        var report = RowDiffReport()
        for (position, row) in new.enumerated() where matchOf[position] == nil {
            let next = claimed[row.identity, default: 0]
            if let queue = candidates[row.identity], next < queue.count {
                replaced[queue[next]] = true
                claimed[row.identity] = next + 1
                report.changed.append(row)
            } else {
                report.added.append(row)
            }
        }
        for (position, row) in old.enumerated() where !oldUsed[position] && !replaced[position] { report.removed.append(row) }

        var run: ReindexRun?
        for (position, row) in new.enumerated() {
            guard let match = matchOf[position], let before = old[match].index, let after = row.index else { continue }
            let shift = after - before
            if var current = run, current.shift == shift, shift != 0 {
                current.last = before
                run = current
            } else {
                if let done = run { report.reindexed.append(done) }
                run = shift != 0 ? ReindexRun(first: before, last: before, shift: shift) : nil
            }
        }
        if let done = run { report.reindexed.append(done) }
        return report
    }
}
