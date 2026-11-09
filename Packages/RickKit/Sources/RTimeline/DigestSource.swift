import Foundation

/// The redacted text of one closed segment as the digest reads it: distinct lines in the order they first appeared, each with the frame that first held it.
struct SourceSegment: Sendable, Equatable {
    let id: Int64
    let bundleID: String
    let appName: String
    let windowTitle: String
    let start: Date
    let end: Date
    let lines: [String]
    let frames: [Int64]
    /// Capture time in milliseconds of each line's frame.
    let times: [Int64]
    private let joined: String
    /// Offset of each line in `joined`, ascending.
    private let starts: [Int]
    private let stems: Set<String>

    init(id: Int64, bundleID: String, appName: String, windowTitle: String, start: Date, end: Date, lines: [String], frames: [Int64], times: [Int64]) {
        (self.id, self.bundleID, self.appName, self.windowTitle, self.start, self.end) = (id, bundleID, appName, windowTitle, start, end)
        (self.lines, self.frames, self.times) = (lines, frames, times)
        var offset = 0, starts: [Int] = []
        for line in lines { starts.append(offset); offset += line.count + 1 }
        self.starts = starts
        joined = lines.joined(separator: " ")
        stems = Set(DigestGrounding.contentWords(joined).map(DigestGrounding.stem))
    }

    /// Where `quote` appears in this segment, ignoring case, accents and whitespace runs: the text as written on screen and the first frame that held it.
    /// O(text length) for the search and O(log lines) for the frame.
    func locate(_ quote: String) -> (quote: String, frameID: Int64, time: Int64)? {
        let needle = DigestGrounding.collapse(quote)
        guard needle.count >= DigestGrounding.minimumQuote, let range = joined.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let offset = joined.distance(from: joined.startIndex, to: range.lowerBound)
        var (low, high) = (0, starts.count)
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return (String(joined[range]), frames[low], times[low])
    }

    /// Whether most of the content words of `text` are words this segment uses, since a model may describe what nobody wrote.
    func supports(_ text: String) -> Bool {
        let words = DigestGrounding.contentWords(text).map(DigestGrounding.stem)
        return !words.isEmpty && Double(words.filter(stems.contains).count) / Double(words.count) >= DigestGrounding.groundedShare
    }
}

/// A piece of screen text that fits the model's window, and the segments it holds.
struct DigestChunk: Sendable, Equatable {
    var text: String
    var segments: [Int64]
}

enum DigestGrounding {
    static let minimumQuote = 8
    static let maximumQuote = 300
    static let groundedShare = 0.5

    static func collapse(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    static func contentWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 }
    }

    /// Plurals and endings differ between the screen and a rewrite, so the first five letters stand for the word.
    static func stem(_ word: String) -> String { String(word.prefix(5)) }

    /// Segments cut into chunks of whole lines that fit `budget` characters, each segment under a one-line header. A segment that does not fit continues in the next
    /// chunk under a repeated header, and a line longer than a chunk is split. O(text length).
    static func chunks(of segments: [SourceSegment], within budget: Int) -> [DigestChunk] {
        let budget = max(budget, 200)
        var chunks: [DigestChunk] = [], text = "", size = 0, members: [Int64] = []
        func flush() {
            if !text.isEmpty { chunks.append(DigestChunk(text: text, segments: members)) }
            (text, size, members) = ("", 0, [])
        }
        for segment in segments {
            let header = "## " + collapse("\(segment.appName) - \(segment.windowTitle)").prefix(120) + "\n"
            let room = budget - header.count - 1
            var headed = false
            for line in segment.lines {
                for piece in stride(from: 0, to: line.count, by: room).map({ String(line.dropFirst($0).prefix(room)) }) {
                    if size > 0, size + piece.count + 1 + (headed ? 0 : header.count) > budget { flush(); headed = false }
                    if !headed {
                        text += header
                        size += header.count
                        headed = true
                        if !members.contains(segment.id) { members.append(segment.id) }
                    }
                    text += piece + "\n"
                    size += piece.count + 1
                }
            }
        }
        flush()
        return chunks
    }
}
