import Foundation

/// The closing tool-call tags a model can leak at the end of text it meant to type.
enum LeakedTags {
    private static let names: Set<String> = ["text", "parameter", "invoke", "function_calls", "tool_use"]

    /// `text` without a trailing run of closing tags whose opener is not earlier in it, and without the whitespace before them. Text with no such tag is returned as it is. O(n) per tag.
    static func stripped(_ text: String) -> String {
        var head = text[...]
        var found = false
        while true {
            while head.last?.isWhitespace == true { head.removeLast() }
            guard head.last == ">", let open = head.range(of: "</", options: .backwards) else { break }
            let name = head[open.upperBound..<head.index(before: head.endIndex)].lowercased()
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), names.contains(name) || name.hasPrefix("antml:"), !opens(name, in: head[..<open.lowerBound]) else { break }
            head = head[..<open.lowerBound]
            found = true
        }
        return found ? String(head) : text
    }

    private static func opens(_ name: String, in text: Substring) -> Bool {
        let lower = text.lowercased(), opener = "<" + name
        var from = lower.startIndex
        while let hit = lower.range(of: opener, range: from..<lower.endIndex) {
            guard let next = lower[hit.upperBound...].first else { return true }
            if next == ">" || next.isWhitespace { return true }
            from = hit.upperBound
        }
        return false
    }
}
