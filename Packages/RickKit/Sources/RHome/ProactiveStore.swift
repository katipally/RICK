import Foundation

/// What the nudge engine remembers between launches: what the person declined, what was already shown, and how much of today's budget is spent.
struct ProactiveState: Codable, Equatable, Sendable {
    struct Block: Codable, Equatable, Sendable {
        var key: String
        var isPattern: Bool
        /// Nil is "Never for this"; a date is a snooze that lapses.
        var until: Date?
    }

    struct Streak: Codable, Equatable, Sendable {
        var count: Int
        var last: Date
    }

    var blocks: [Block] = []
    /// When each id was last shown, so a producer that keeps resubmitting it stays quiet.
    var delivered: [String: Date] = [:]
    /// Dismissals in a row per kind, reset by an accepted suggestion.
    var streaks: [String: Streak] = [:]
    var shown: [String: Date] = [:]
    var lastShown: Date?
    var usageDay: Date?
    var usedToday = 0
}

/// `state.json` under `~/.rick/proactive`. A nil location keeps everything in memory.
struct ProactiveStore: Sendable {
    let url: URL?

    func load() -> ProactiveState {
        guard let url, let data = try? Data(contentsOf: url) else { return ProactiveState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ProactiveState.self, from: data)) ?? ProactiveState()
    }

    func save(_ state: ProactiveState) {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(state).write(to: url, options: .atomic)
        } catch { RickLog.error("Could not save proactive state: \(error.localizedDescription)") }
    }
}

/// One line of the tuning log: what was submitted and decided, or how the person answered. Only the title is kept, never detail or screen text.
public struct ProactiveLogEntry: Codable, Sendable, Equatable, Identifiable {
    public var at: Date
    public var suggestion: String
    public var kind: Suggestion.Kind
    public var title: String
    public var urgency: Suggestion.Urgency
    public var confidence: Double
    /// Set on the line that records a decision.
    public var decision: String?
    public var reason: String?
    /// Set on the line that records the person's answer, or what ended the suggestion.
    public var response: String?
    public var id: String { "\(at.timeIntervalSince1970)|\(suggestion)|\(decision ?? response ?? "")" }
    /// The line records the person turning the suggestion down: Never, or a dismiss action. `ProactiveCenter` writes these two responses.
    public var declined: Bool { response == "never" || response?.hasPrefix("dismissed") == true }
}

/// A capped JSON-lines log, newest last. O(1) per append; trimmed to `cap` lines once it grows a quarter past it.
final class ProactiveLog {
    static let titleLimit = 80
    private let url: URL?
    private let cap: Int
    private(set) var entries: [ProactiveLogEntry]

    init(url: URL?, cap: Int = 500) {
        self.url = url; self.cap = cap
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = (url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").split(separator: "\n")
        entries = lines.suffix(cap).compactMap { try? decoder.decode(ProactiveLogEntry.self, from: Data($0.utf8)) }
    }

    func record(_ s: Suggestion, at: Date, decision: String? = nil, reason: String? = nil, response: String? = nil) {
        append(ProactiveLogEntry(at: at, suggestion: s.id, kind: s.kind, title: String(s.title.prefix(Self.titleLimit)), urgency: s.urgency,
                                 confidence: s.confidence, decision: decision, reason: reason, response: response))
    }

    private func append(_ entry: ProactiveLogEntry) {
        entries.append(entry)
        let trimmed = entries.count > cap + cap / 4
        if trimmed { entries.removeFirst(entries.count - cap) }
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if trimmed || !FileManager.default.fileExists(atPath: url.path) {
                let text = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
                try text.write(to: url, atomically: true, encoding: .utf8)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data((String(decoding: try encoder.encode(entry), as: UTF8.self) + "\n").utf8))
            }
        } catch { RickLog.error("Could not write the proactive log: \(error.localizedDescription)") }
    }
}
