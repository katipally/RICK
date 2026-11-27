import Foundation

/// Readable text from HTML in one linear pass over the bytes. Never throws; garbage in gives less text out.
package enum HTMLText {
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

    private static let voids: Set<String> = ["br", "hr", "img", "input", "meta", "link", "area", "base", "col", "embed", "source", "track", "wbr", "param"]
    private static let cutTags: Set<String> = ["nav", "header", "footer", "aside", "menu"]
    private static let cutRoles: Set<String> = ["navigation", "banner", "contentinfo", "complementary", "menu", "menubar"]
    private static let cutNames: Set<String> = ["nav", "navbar", "navbox", "navigation", "menu", "sidebar", "breadcrumb", "breadcrumbs", "toc", "mw-editsection", "mw-jump-link"]
    private static let linkOpen = Array("\u{E000}".utf8), linkClose = Array("\u{E001}".utf8), mainOpen = Array("\u{E002}".utf8), mainClose = Array("\u{E003}".utf8)

    /// The page as an article: what sits in `<main>`, `<article>` or `role=main` when that is most of the page, with navigation, headers, footers, asides, menus and blocks that are all links left out.
    /// Class and id names are matched whole and only as a hint. O(bytes).
    package static func article(_ html: String) -> (title: String, text: String) {
        let (title, marked) = plain(html, article: true)
        var focus = "", whole = "", depth = 0, focusSize = 0, wholeSize = 0
        for character in marked {
            switch character {
            case "\u{E002}": depth += 1; if depth == 1, !focus.isEmpty { focus += "\n\n" }
            case "\u{E003}": depth -= 1
            default:
                whole.append(character)
                if depth > 0 { focus.append(character) }
                if !character.isWhitespace, character != "\u{E000}", character != "\u{E001}" { wholeSize += 1; if depth > 0 { focusSize += 1 } }
            }
        }
        return (title, collapse(dropLinkBlocks(focusSize >= 200 && focusSize * 3 >= wholeSize ? focus : whole)))
    }

    /// Blocks of five or more links where the links are nearly all of the text, such as a menu that no tag names, are cut; the link markers go either way. O(length).
    private static func dropLinkBlocks(_ text: String) -> String {
        var kept: [String] = [], block: [Substring] = []
        func end() {
            defer { block = [] }
            var links = 0, inLink = false, linkText = 0, all = 0
            for line in block { for character in line {
                switch character {
                case "\u{E000}": inLink = true; links += 1
                case "\u{E001}": inLink = false
                case _ where character.isWhitespace: break
                default: all += 1; if inLink { linkText += 1 }
                }
            } }
            if !(links >= 5 && linkText * 5 >= all * 4) { kept += block.map { String($0.filter { $0 != "\u{E000}" && $0 != "\u{E001}" }) } + [""] }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) { if line.allSatisfy(\.isWhitespace) { end() } else { block.append(line) } }
        end()
        return kept.joined(separator: "\n")
    }

    package static func plain(_ html: String, article: Bool = false) -> (title: String, text: String) {
        let bytes = Array(html.utf8)
        var regions = Regions()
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
                if article {
                    if closing { regions.close(name, into: &out) }
                    else { regions.open(name, attributes: attributes(bytes, i + 1, end), selfClosing: end >= 2 && bytes[end - 2] == UInt8(ascii: "/"), into: &out) }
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

    /// Open elements of a page read as an article: what sits inside navigation is cut when its element closes, and the main content and each link are bracketed with markers.
    /// An element left unclosed cuts nothing. A close pops everything above its element, so each element is pushed and popped once: O(bytes).
    private struct Regions {
        private enum Role { case plain, cut, main, link }
        private var stack: [(name: String, role: Role)] = []
        private var counts: [String: Int] = [:]
        private var cutDepth = 0, mainDepth = 0, cutStart = 0

        mutating func open(_ name: String, attributes: (role: String, id: String, classes: [String]), selfClosing: Bool, into out: inout [UInt8]) {
            guard !name.isEmpty, !selfClosing, !HTMLText.voids.contains(name) else { return }
            let structural = ["html", "body", "main", "article"].contains(name)
            let named = !structural && ([attributes.id] + attributes.classes).contains { HTMLText.cutNames.contains($0) }
            let role: Role = HTMLText.cutTags.contains(name) || HTMLText.cutRoles.contains(attributes.role) || named ? .cut
                : name == "main" || name == "article" || attributes.role == "main" ? .main : name == "a" ? .link : .plain
            stack.append((name, role))
            counts[name, default: 0] += 1
            switch role {
            case .cut: if cutDepth == 0 { cutStart = out.count }; cutDepth += 1
            case .main: if mainDepth == 0 { out += HTMLText.mainOpen }; mainDepth += 1
            case .link: out += HTMLText.linkOpen
            case .plain: break
            }
        }

        mutating func close(_ name: String, into out: inout [UInt8]) {
            guard counts[name, default: 0] > 0 else { return }
            while let top = stack.popLast() {
                counts[top.name, default: 1] -= 1
                switch top.role {
                case .cut: cutDepth -= 1; if cutDepth == 0 { out.removeSubrange(cutStart...) }
                case .main: mainDepth -= 1; if mainDepth == 0 { out += HTMLText.mainClose }
                case .link: out += HTMLText.linkClose
                case .plain: break
                }
                if top.name == name { break }
            }
        }
    }

    /// The `role`, `id` and `class` words of the tag in `bytes[start..<end]`, lowercased. O(tag length).
    private static func attributes(_ bytes: [UInt8], _ start: Int, _ end: Int) -> (role: String, id: String, classes: [String]) {
        var found = (role: "", id: "", classes: [String]())
        var i = start
        func space(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
        while i < end, !space(bytes[i]), bytes[i] != UInt8(ascii: ">") { i += 1 }
        while i < end {
            while i < end, space(bytes[i]) || bytes[i] == UInt8(ascii: "/") { i += 1 }
            guard i < end, bytes[i] != UInt8(ascii: ">") else { break }
            let nameStart = i
            while i < end, !space(bytes[i]), bytes[i] != UInt8(ascii: "="), bytes[i] != UInt8(ascii: ">"), bytes[i] != UInt8(ascii: "/") { i += 1 }
            let name = String(decoding: bytes[nameStart..<i], as: UTF8.self).lowercased()
            while i < end, space(bytes[i]) { i += 1 }
            guard i < end, bytes[i] == UInt8(ascii: "=") else { continue }
            i += 1
            while i < end, space(bytes[i]) { i += 1 }
            var valueStart = i, valueEnd = i
            if i < end, bytes[i] == UInt8(ascii: "\"") || bytes[i] == UInt8(ascii: "'") {
                let quote = bytes[i]
                i += 1; valueStart = i
                while i < end, bytes[i] != quote { i += 1 }
                valueEnd = i; i += 1
            } else {
                while i < end, !space(bytes[i]), bytes[i] != UInt8(ascii: ">") { i += 1 }
                valueEnd = i
            }
            let value = String(decoding: bytes[valueStart..<min(valueEnd, end)], as: UTF8.self).lowercased()
            switch name {
            case "role": found.role = value.split(separator: " ").first.map(String.init) ?? ""
            case "id": found.id = value
            case "class": found.classes = value.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
            default: break
            }
        }
        return found
    }

    /// The page's http(s) links with text, in page order, one per address, as absolute addresses. At most `limit`. O(bytes).
    static func links(_ html: String, base: URL, limit: Int) -> [(text: String, url: String)] {
        let bytes = Array(html.utf8)
        var found: [(text: String, url: String)] = [], seen = Set<String>(), i = 0
        while i + 2 < bytes.count, found.count < limit {
            guard bytes[i] == UInt8(ascii: "<"), bytes[i + 1] | 0x20 == UInt8(ascii: "a"), bytes[i + 2] <= 0x20 else { i += 1; continue }
            let end = tagEnd(bytes, i)
            let tag = String(decoding: bytes[i..<end], as: UTF8.self)
            i = end
            guard let match = tag.firstMatch(of: /\shref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+))/.ignoresCase()), case let raw = decode(String(match.1 ?? match.2 ?? match.3 ?? "")).trimmingCharacters(in: .whitespaces),
                  !raw.hasPrefix("#"), let url = URL(string: raw, relativeTo: base)?.absoluteURL, ["http", "https"].contains(url.scheme?.lowercased()), seen.insert(url.absoluteString).inserted else { continue }
            let inner = Array(bytes[end..<min(end + 600, bytes.count)])
            let text = inline(String(decoding: inner[..<(find(inner, "</a", from: 0, caseInsensitive: true) ?? inner.count)], as: UTF8.self))
            if !text.isEmpty { found.append((text, url.absoluteString)) }
        }
        return found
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
