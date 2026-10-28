import Foundation

/// Readable text from HTML in one linear pass over the bytes. Never throws; garbage in gives less text out.
enum HTMLText {
    private static let skipped: Set<String> = ["script", "style", "noscript", "svg", "template", "iframe", "canvas"]
    private static let blocks: Set<String> = [
        "p", "div", "br", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "section", "article", "header", "footer", "ul", "ol",
        "table", "blockquote", "pre", "hr", "form", "nav", "main", "aside", "dl", "dt", "dd", "figure", "figcaption", "details", "summary"
    ]
    private static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "\u{2014}", "hellip": "…",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™", "bull": "•",
        "middot": "·", "laquo": "«", "raquo": "»", "euro": "€", "pound": "£", "times": "×", "deg": "°"
    ]

    static func plain(_ html: String) -> (title: String, text: String) {
        let bytes = Array(html.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count / 2)
        var title = ""
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte == UInt8(ascii: "<"), i + 1 < bytes.count, isTagStart(bytes[i + 1]) {
                if startsWith(bytes, i, "<!--") { i = find(bytes, "-->", from: i + 4).map { $0 + 3 } ?? bytes.count; continue }
                let end = tagEnd(bytes, i)
                let closing = bytes[i + 1] == UInt8(ascii: "/")
                let name = tagName(bytes, i + (closing ? 2 : 1))
                if !closing && skipped.contains(name) && bytes[end - 1] != UInt8(ascii: "/") {
                    i = find(bytes, "</" + name, from: end, caseInsensitive: true).map { tagEnd(bytes, $0) } ?? bytes.count
                    continue
                }
                if !closing && name == "title" {
                    let close = find(bytes, "</title", from: end, caseInsensitive: true) ?? bytes.count
                    title = collapse(decode(String(decoding: bytes[end..<close], as: UTF8.self)))
                    i = close
                    continue
                }
                if name == "li" { if !closing { out.append(contentsOf: Array("\n- ".utf8)) } }
                else if blocks.contains(name) { out.append(UInt8(ascii: "\n")) }
                else if name == "td" || name == "th" { out.append(UInt8(ascii: " ")) }
                i = end
            } else if byte == UInt8(ascii: "&") {
                let (text, next) = entity(bytes, i)
                out.append(contentsOf: Array(text.utf8))
                i = next
            } else {
                out.append(byte)
                i += 1
            }
        }
        return (title, collapse(String(decoding: out, as: UTF8.self)))
    }

    /// Entities decoded and whitespace squeezed; for fragments such as one search snippet.
    static func inline(_ html: String) -> String { plain(html).text.replacingOccurrences(of: "\n", with: " ") }

    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let bytes = Array(text.utf8)
        var out = "", i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "&") { let (decoded, next) = entity(bytes, i); out += decoded; i = next }
            else { var j = i; while j < bytes.count, bytes[j] != UInt8(ascii: "&") { j += 1 }; out += String(decoding: bytes[i..<j], as: UTF8.self); i = j }
        }
        return out
    }

    private static func isTagStart(_ b: UInt8) -> Bool { b == UInt8(ascii: "/") || b == UInt8(ascii: "!") || (b | 0x20 >= UInt8(ascii: "a") && b | 0x20 <= UInt8(ascii: "z")) }

    /// Index just past the closing `>`, ignoring any inside quotes.
    private static func tagEnd(_ bytes: [UInt8], _ start: Int) -> Int {
        var quote: UInt8?
        var i = start + 1
        while i < bytes.count {
            let b = bytes[i]
            if let q = quote { if b == q { quote = nil } }
            else if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") { quote = b }
            else if b == UInt8(ascii: ">") { return i + 1 }
            i += 1
        }
        return bytes.count
    }

    private static func tagName(_ bytes: [UInt8], _ start: Int) -> String {
        var i = start
        while i < bytes.count, bytes[i] | 0x20 >= UInt8(ascii: "a") && bytes[i] | 0x20 <= UInt8(ascii: "z") || (i > start && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9")) { i += 1 }
        return String(decoding: bytes[start..<i], as: UTF8.self).lowercased()
    }

    private static func startsWith(_ bytes: [UInt8], _ i: Int, _ prefix: String) -> Bool {
        let p = Array(prefix.utf8)
        return i + p.count <= bytes.count && bytes[i..<i + p.count].elementsEqual(p)
    }

    private static func find(_ bytes: [UInt8], _ needle: String, from: Int, caseInsensitive: Bool = false) -> Int? {
        let n = Array((caseInsensitive ? needle.lowercased() : needle).utf8)
        guard !n.isEmpty, bytes.count >= n.count, from <= bytes.count - n.count else { return nil }
        for i in from...(bytes.count - n.count) {
            var matched = true
            for k in 0..<n.count where (caseInsensitive && bytes[i + k] >= 65 && bytes[i + k] <= 90 ? bytes[i + k] + 32 : bytes[i + k]) != n[k] { matched = false; break }
            if matched { return i }
        }
        return nil
    }

    private static func entity(_ bytes: [UInt8], _ start: Int) -> (String, Int) {
        var end = start + 1
        while end < bytes.count, end - start <= 10, bytes[end] != UInt8(ascii: ";"), bytes[end] != UInt8(ascii: " "), bytes[end] != UInt8(ascii: "&") { end += 1 }
        guard end < bytes.count, bytes[end] == UInt8(ascii: ";") else { return ("&", start + 1) }
        let name = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let code = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            if let code, let scalar = Unicode.Scalar(code) { return (String(Character(scalar)), end + 1) }
        } else if let value = entities[name] ?? entities[name.lowercased()] { return (value, end + 1) }
        return ("&", start + 1)
    }

    /// Spaces squeezed, lines trimmed, runs of blank lines cut to one.
    private static func collapse(_ text: String) -> String {
        var lines: [String] = []
        var blank = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\u{A0}" }).joined(separator: " ")
            if line.isEmpty { blank = true; continue }
            if blank, !lines.isEmpty { lines.append("") }
            blank = false
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}
