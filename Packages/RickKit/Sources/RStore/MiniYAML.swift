import Foundation
import RChat

/// The YAML subset a routine file's settings use, read into a `JSONValue` tree.
/// Block maps and lists in 2-space steps, flow `[a, b]` and `{k: v}` (also over several lines), plain, single and double quoted scalars, `|` and `>` block text with optional `-`, and `#` comments.
/// Tabs, anchors, aliases, tags, several documents, duplicate keys and odd indentation are refused with the line they are on.
enum MiniYAML {
    struct Failure: Error, Equatable {
        var line: Int
        var message: String
    }

    /// `lines` maps a node's path (`steps[1].run`) to the line its key or item starts on, so a later check can point at it.
    struct Document {
        var value: JSONValue
        var lines: [String: Int]
    }

    static let maxDepth = 32

    /// `firstLine` is the number of the first line of `text` in its file. O(bytes): each line is read once and each flow collection is scanned twice.
    static func parse(_ text: String, firstLine: Int = 1) throws -> Document {
        var parser = Parser(text, firstLine: firstLine)
        return try parser.document()
    }

    private struct Line {
        var number: Int
        var indent: Int
        /// The line after its indent, with trailing blanks cut.
        var text: Substring
        var full: Substring
    }

    private struct Parser {
        var lines: [Line] = []
        var at = 0
        var depth = 0
        var positions: [String: Int] = [:]

        init(_ text: String, firstLine: Int) {
            for (offset, piece) in text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.enumerated() {
                var full = piece
                while let last = full.last, last == " " || last == "\r" || last == "\t" { full.removeLast() }
                let indent = full.prefix { $0 == " " }.count
                lines.append(Line(number: firstLine + offset, indent: indent, text: full.dropFirst(indent), full: full))
            }
        }

        func fail(_ line: Int, _ message: String) -> Failure { Failure(line: line, message: message) }

        mutating func document() throws -> Document {
            guard let first = try peek() else { return Document(value: .object([:]), lines: [:]) }
            guard first.indent == 0 else { throw fail(first.number, "Settings start at the left edge.") }
            let value = try block(indent: 0, path: "")
            if let extra = try peek() { throw fail(extra.number, "Unexpected indentation.") }
            return Document(value: value, lines: positions)
        }

        /// The next line that holds structure, after blank and comment lines.
        mutating func peek() throws -> Line? {
            while at < lines.count, lines[at].text.isEmpty || lines[at].text.first == "#" { at += 1 }
            guard at < lines.count else { return nil }
            let line = lines[at]
            if line.text.first == "\t" { throw fail(line.number, "Tabs are not allowed. Indent with spaces.") }
            if line.indent == 0, line.text == "---" || line.text == "..." { throw fail(line.number, "Only one document is supported.") }
            guard line.indent % 2 == 0 else { throw fail(line.number, "Indent with multiples of 2 spaces.") }
            return line
        }

        mutating func block(indent: Int, path: String) throws -> JSONValue {
            depth += 1
            defer { depth -= 1 }
            guard depth <= MiniYAML.maxDepth else { throw fail(lines[at].number, "Nested more than \(MiniYAML.maxDepth) levels deep.") }
            let line = lines[at]
            if line.text.hasPrefix("- ") || line.text == "-" { return try list(indent: indent, path: path) }
            if entry(line) != nil { return try map(indent: indent, path: path) }
            at += 1
            return try inline(line.text, line: line.number)
        }

        mutating func map(indent: Int, path: String) throws -> JSONValue {
            var object: [String: JSONValue] = [:]
            while let line = try peek(), line.indent >= indent {
                guard line.indent == indent else { throw fail(line.number, "Unexpected indentation.") }
                guard let (key, rest) = entry(line) else { throw fail(line.number, "Expected `key: value`.") }
                guard object[key] == nil else { throw fail(line.number, "Duplicate key `\(key)`.") }
                let here = path.isEmpty ? key : path + "." + key
                positions[here] = line.number
                at += 1
                object[key] = try value(rest, indent: indent, line: line, path: here)
            }
            return .object(object)
        }

        mutating func list(indent: Int, path: String) throws -> JSONValue {
            var items: [JSONValue] = []
            while let line = try peek(), line.indent >= indent {
                guard line.indent == indent else { throw fail(line.number, "Unexpected indentation.") }
                guard line.text.hasPrefix("- ") || line.text == "-" else { throw fail(line.number, "Expected a list item starting with `- `.") }
                let here = "\(path)[\(items.count)]"
                positions[here] = line.number
                let spaces = line.text.dropFirst().prefix { $0 == " " }.count
                let content = line.text.dropFirst(1 + spaces)
                if content.isEmpty || content.first == "#" {
                    at += 1
                    if let next = try peek(), next.indent > indent { items.append(try block(indent: next.indent, path: here)) } else { items.append(.null) }
                } else {
                    // What follows the dash reads as a line of its own at the column it starts in, so `- key: v` opens a map whose other keys line up under `key`.
                    let column = indent + 1 + spaces
                    lines[at] = Line(number: line.number, indent: column, text: content, full: line.full)
                    items.append(try block(indent: column, path: here))
                }
            }
            return .array(items)
        }

        mutating func value(_ rest: Substring, indent: Int, line: Line, path: String) throws -> JSONValue {
            if rest.isEmpty || rest.first == "#" {
                guard let next = try peek() else { return .null }
                let sameLevelList = next.indent == indent && (next.text.hasPrefix("- ") || next.text == "-")
                return try next.indent > indent || sameLevelList ? block(indent: next.indent, path: path) : .null
            }
            if rest.first == "|" || rest.first == ">" { return try blockText(header: rest, indent: indent, line: line) }
            return try inline(rest, line: line.number)
        }

        /// `key: rest`, or nil when the line is not a key. A key is plain text up to the first `: ` (or a final `:`), or a quoted string followed by `:`.
        func entry(_ line: Line) -> (String, Substring)? {
            let text = line.text
            guard let first = text.first, !"[{".contains(first) else { return nil }
            if first == "\"" || first == "'" {
                let chars = Array(text)
                guard let (key, end) = try? Quoted.read(chars, from: 0, line: line.number), end < chars.count else { return nil }
                let after = chars[end...].drop { $0 == " " }
                guard after.first == ":", after.dropFirst().first.map({ $0 == " " }) ?? true else { return nil }
                return (key, Substring(String(after.dropFirst())).drop { $0 == " " })
            }
            for index in text.indices where text[index] == ":" {
                let next = text.index(after: index)
                if next == text.endIndex || text[next] == " " {
                    guard !text[..<index].isEmpty else { return nil }
                    return (String(text[..<index]).trimmingCharacters(in: .whitespaces), text[next...].drop { $0 == " " })
                }
            }
            return nil
        }

        /// A scalar, a quoted string, or a flow collection starting in `text`, which may run on over the next lines.
        mutating func inline(_ text: Substring, line: Int) throws -> JSONValue {
            if text.first == "[" || text.first == "{" { return try flow(text, line: line) }
            if text.first == "\"" || text.first == "'" {
                let chars = Array(text)
                let (string, end) = try Quoted.read(chars, from: 0, line: line)
                let tail = String(chars[end...]).trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty || tail.first == "#" else { throw fail(line, "Unexpected text after the closing quote.") }
                return .string(string)
            }
            return try Scalar.plain(cutComment(text), line: line)
        }

        mutating func blockText(header: Substring, indent: Int, line: Line) throws -> JSONValue {
            let marks = cutComment(header)
            let folded = marks.first == ">", strip = marks.dropFirst() == "-"
            guard marks.dropFirst().isEmpty || strip else { throw fail(line.number, "Block text takes `|`, `>`, `|-` or `>-`.") }
            var content: [Substring] = [], base: Int?
            while at < lines.count {
                let next = lines[at]
                if next.text.isEmpty { content.append(""); at += 1; continue }
                if next.indent <= indent { break }
                base = base ?? next.indent
                guard next.indent >= base! else { throw fail(next.number, "Block text lines may not start left of the first line.") }
                content.append(next.full.dropFirst(base!))
                at += 1
            }
            while content.last?.isEmpty == true { content.removeLast() }
            var text = ""
            for (index, piece) in content.enumerated() {
                if !folded { text += (index > 0 ? "\n" : "") + piece; continue }
                if piece.isEmpty { text += "\n" } else { text += (text.isEmpty || text.hasSuffix("\n") ? "" : " ") + piece }
            }
            return .string(text + (strip || content.isEmpty ? "" : "\n"))
        }

        /// Gathers lines until the brackets balance, then reads them as one flow value. Quotes only open where a value can start, so an apostrophe in a word does not.
        mutating func flow(_ first: Substring, line: Int) throws -> JSONValue {
            var buffer = "", balance = 0, quote: Character?, escaped = false, piece = first
            while true {
                var cut = piece.endIndex, previous: Character = " "
                scan: for index in piece.indices {
                    let c = piece[index]
                    if let open = quote {
                        if escaped { escaped = false } else if c == "\\" && open == "\"" { escaped = true } else if c == open { quote = nil }
                    } else if c == "#" && previous.isWhitespace { cut = index; break scan }
                    else if (c == "\"" || c == "'") && (previous.isWhitespace || "[{,:".contains(previous)) { quote = c }
                    else if c == "[" || c == "{" { balance += 1 }
                    else if c == "]" || c == "}" { balance -= 1 }
                    previous = c
                }
                buffer += String(piece[..<cut]) + "\n"
                if balance <= 0 && quote == nil { break }
                guard at < lines.count else { throw fail(line, "A `\(first.first!)` is never closed.") }
                piece = lines[at].full
                at += 1
            }
            var reader = Flow(chars: Array(buffer), firstLine: line)
            let value = try reader.value()
            reader.skipSpace()
            guard reader.pos == reader.chars.count else { throw fail(reader.currentLine, "Unexpected text after the closing bracket.") }
            return value
        }

        func cutComment(_ text: Substring) -> Substring {
            var previous: Character = " "
            for index in text.indices {
                if text[index] == "#" && previous.isWhitespace { return text[..<index].trimmingCharacters(in: .whitespaces)[...] }
                previous = text[index]
            }
            return text.trimmingCharacters(in: .whitespaces)[...]
        }
    }

    enum Scalar {
        /// An unquoted value: `true`, `false`, `null`, `~`, a number, or text.
        static func plain(_ text: Substring, line: Int) throws -> JSONValue {
            switch text {
            case "", "null", "~": return .null
            case "true": return .bool(true)
            case "false": return .bool(false)
            default: break
            }
            if "&*!".contains(text.first!) { throw Failure(line: line, message: "Anchors, aliases and tags are not supported. Quote text that starts with \(text.first!).") }
            return isNumber(text) ? .number(Double(text)!) : .string(String(text))
        }

        private static func isNumber(_ text: Substring) -> Bool {
            let body = text.first == "-" ? text.dropFirst() : text
            let parts = body.split(separator: ".", omittingEmptySubsequences: false)
            return (1...2).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
        }
    }

    enum Quoted {
        /// The string quoted at `chars[from]` and the index after its closing quote. Double quotes take `\n \t \r \" \\ \/ \b \f \uXXXX`; single quotes take `''` for a quote.
        static func read(_ chars: [Character], from: Int, line: Int) throws -> (String, Int) {
            let open = chars[from]
            var out = "", index = from + 1
            while index < chars.count {
                let c = chars[index]
                if c == open {
                    if open == "'", index + 1 < chars.count, chars[index + 1] == "'" { out.append("'"); index += 2; continue }
                    return (out, index + 1)
                }
                guard c == "\\", open == "\"" else { out.append(c); index += 1; continue }
                guard index + 1 < chars.count else { break }
                let code = chars[index + 1]
                index += 2
                switch code {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "b": out.append("\u{8}")
                case "f": out.append("\u{c}")
                case "\"", "\\", "/": out.append(code)
                case "u":
                    guard var unit = hex(chars, index) else { throw Failure(line: line, message: "\\u takes 4 hex digits.") }
                    index += 4
                    if (0xD800..<0xDC00).contains(unit), index + 1 < chars.count, chars[index] == "\\", chars[index + 1] == "u", let low = hex(chars, index + 2), (0xDC00..<0xE000).contains(low) {
                        unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                        index += 6
                    }
                    guard let scalar = Unicode.Scalar(unit) else { throw Failure(line: line, message: "\\u names no character.") }
                    out.unicodeScalars.append(scalar)
                default: throw Failure(line: line, message: "Unsupported escape \\\(code). Use \\n, \\t, \\\", \\\\ or \\uXXXX.")
                }
            }
            throw Failure(line: line, message: "A quoted string is never closed.")
        }

        private static func hex(_ chars: [Character], _ at: Int) -> UInt32? {
            guard at + 4 <= chars.count else { return nil }
            return UInt32(String(chars[at..<at + 4]), radix: 16)
        }
    }

    /// One flow collection already gathered into `chars`, newlines kept as spaces.
    private struct Flow {
        let chars: [Character]
        let firstLine: Int
        var pos = 0
        var depth = 0

        init(chars: [Character], firstLine: Int) { self.chars = chars; self.firstLine = firstLine }

        var currentLine: Int { firstLine + chars[..<min(pos, chars.count)].filter { $0 == "\n" }.count }

        func fail(_ message: String) -> Failure { Failure(line: currentLine, message: message) }

        mutating func skipSpace() { while pos < chars.count, chars[pos].isWhitespace { pos += 1 } }

        mutating func value() throws -> JSONValue {
            skipSpace()
            guard pos < chars.count else { throw fail("A value is missing.") }
            depth += 1
            defer { depth -= 1 }
            guard depth <= MiniYAML.maxDepth else { throw fail("Nested more than \(MiniYAML.maxDepth) levels deep.") }
            switch chars[pos] {
            case "[": return try sequence()
            case "{": return try mapping()
            case "\"", "'":
                let (string, end) = try Quoted.read(chars, from: pos, line: firstLine)
                pos = end
                return .string(string)
            default: return try Scalar.plain(plain(inKey: false)[...], line: firstLine)
            }
        }

        mutating func sequence() throws -> JSONValue {
            pos += 1
            var items: [JSONValue] = []
            while true {
                skipSpace()
                guard pos < chars.count else { throw fail("A `[` is never closed.") }
                if chars[pos] == "]" { pos += 1; return .array(items) }
                items.append(try value())
                skipSpace()
                if pos < chars.count, chars[pos] == "," { pos += 1 } else if pos < chars.count, chars[pos] != "]" { throw fail("Expected `,` or `]`.") }
            }
        }

        mutating func mapping() throws -> JSONValue {
            pos += 1
            var object: [String: JSONValue] = [:]
            while true {
                skipSpace()
                guard pos < chars.count else { throw fail("A `{` is never closed.") }
                if chars[pos] == "}" { pos += 1; return .object(object) }
                let key: String
                if chars[pos] == "\"" || chars[pos] == "'" {
                    let (string, end) = try Quoted.read(chars, from: pos, line: firstLine)
                    key = string
                    pos = end
                } else {
                    key = plain(inKey: true)
                }
                guard object[key] == nil else { throw fail("Duplicate key `\(key)`.") }
                skipSpace()
                guard pos < chars.count, chars[pos] == ":" else { throw fail("Expected `:` after `\(key)`.") }
                pos += 1
                object[key] = try value()
                skipSpace()
                if pos < chars.count, chars[pos] == "," { pos += 1 } else if pos < chars.count, chars[pos] != "}" { throw fail("Expected `,` or `}`.") }
            }
        }

        /// Unquoted text up to `,`, a closing bracket or, in a key, the `:` that ends it.
        mutating func plain(inKey: Bool) -> String {
            let start = pos
            while pos < chars.count {
                let c = chars[pos]
                if ",]}".contains(c) { break }
                if inKey, c == ":", pos + 1 >= chars.count || chars[pos + 1].isWhitespace || ",}".contains(chars[pos + 1]) { break }
                pos += 1
            }
            return String(chars[start..<pos]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
