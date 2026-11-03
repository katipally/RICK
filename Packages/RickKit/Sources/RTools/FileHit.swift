import Foundation

public struct FileHit: Sendable, Equatable {
    /// What found the file: its name or words inside it.
    public enum Via: Sendable, Equatable { case name, content }

    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date
    public let score: Double
    /// The passage that matched, for a hit found inside the file.
    public let snippet: String?
    public let via: Via

    public init(path: String, name: String, isDirectory: Bool, size: Int64, modified: Date, score: Double, snippet: String? = nil, via: Via = .name) {
        self.path = path; self.name = name; self.isDirectory = isDirectory; self.size = size; self.modified = modified; self.score = score; self.snippet = snippet; self.via = via
    }

    func with(score: Double, snippet: String?? = nil) -> FileHit {
        FileHit(path: path, name: name, isDirectory: isDirectory, size: size, modified: modified, score: score, snippet: snippet ?? self.snippet, via: via)
    }

    /// One line of at most `limit` characters, for a result list.
    static func excerpt(_ text: String, limit: Int = 200) -> String {
        let line = text.prefix(limit * 4).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit)) + "..." : line
    }
}

/// How hard `search` tries. Interactive is for a person typing and gets a short time for the content leg; thorough is for a tool call and gets longer.
public enum FileSearchMode: Sendable { case interactive, thorough }
