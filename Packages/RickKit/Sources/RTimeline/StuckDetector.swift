import Foundation
import RHome

/// The same error-like text seen again and again in one app: a deterministic sign the person is stuck. No model reads anything here.
struct StuckDetector: Sendable {
    struct Limits: Sendable, Equatable {
        /// Sightings of one error that make a signal.
        var repeats = 3
        /// Seconds the sightings must fall in.
        var window: TimeInterval = 600
        /// Seconds between two sightings of the same error that count apart, so one error sitting on screen is one sighting until it has been there a while.
        var spacing: TimeInterval = 30
        /// Seconds before the same error signals again.
        var cooldown: TimeInterval = 900
        /// Errors tracked at once; the least recent go first.
        var tracked = 64
        /// Error lines taken from one frame.
        var perFrame = 8
    }

    struct Signal: Sendable, Equatable {
        var bundleID: String
        var appName: String
        var signature: String
        /// The line as it was on screen, cut to `quoteLimit`.
        var quote: String
        var count: Int
        var first: Date
        var last: Date
    }

    private struct Key: Hashable { var bundleID: String; var signature: String }

    private struct Track {
        var sightings: [Date]
        var quote: String
        var signalled: Date?
    }

    static let quoteLimit = 200
    private static let lineRange = 6...400

    /// Phrases that make a line an error on their own.
    private static let phrases = [
        "error:", "error[", "error (", "fatal:", "fatal error", "exception:", "exception in", "uncaught ", "unhandled ", "traceback (most recent", "build failed", "build failure",
        "compilation failed", "compile error", "failed to ", "failed with", "failure:", "permission denied", "operation not permitted", "command not found", "no such file or directory",
        "segmentation fault", "cannot find module", "module not found", "syntaxerror", "typeerror", "referenceerror", "econnrefused", "connection refused", "timed out", "panic:", "npm err"
    ]
    private static let exitCode = (cues: ["exit", "returned"], pattern: NSRegularExpression.constant(#"(?:exit(?:ed)?(?: with)?(?: code| status)?|returned)\s*(?:non-zero|[1-9]\d*)\b"#))
    /// An HTTP 4xx or 5xx, with the status in the first group.
    private static let httpStatus = [
        (cues: ["http", "status", "error", "code", "response"], pattern: NSRegularExpression.constant(#"\b(?:http|status|error|code|response)\b[\s:=]*([45]\d\d)\b"#)),
        (cues: ["not found", "forbidden", "unauthorized", "bad request", "internal server error", "bad gateway", "service unavailable", "gateway timeout", "too many requests"],
         pattern: NSRegularExpression.constant(#"\b([45]\d\d)\s+(?:not found|forbidden|unauthorized|bad request|internal server error|bad gateway|service unavailable|gateway timeout|too many requests)\b"#))
    ]
    private static let clean = NSRegularExpression.constant(#"\b(?:0|no|zero|without)\s+(?:errors?|failures?|failed|warnings?)\b|\berrors?:\s*0\b"#)
    private static let digits = NSRegularExpression.constant(#"\d+"#)

    var limits: Limits
    private var tracks: [Key: Track] = [:]

    init(limits: Limits = Limits()) { self.limits = limits }

    var trackedCount: Int { tracks.count }

    /// Reads the error-like lines of one frame's redacted text and returns a signal for each error now seen `repeats` times in `window` seconds in this app, then none
    /// for it until `cooldown` has passed. A line matches only when one of a fixed set of phrases, or an exit code or an HTTP 4xx or 5xx, is in it, and not when it says
    /// there were none. O(text length) to find the lines and O(1) per error line after that, with at most `tracked` errors and `repeats * 2` times held for each.
    mutating func observe(_ text: String, bundleID: String, appName: String, at now: Date) -> [Signal] {
        var signals: [Signal] = []
        var taken = Set<String>()
        for line in Self.errorLines(in: text, limit: limits.perFrame) {
            let signature = Self.signature(of: line)
            guard taken.insert(signature).inserted else { continue }
            let key = Key(bundleID: bundleID, signature: signature)
            var track = tracks[key] ?? Track(sightings: [], quote: line, signalled: nil)
            track.quote = line
            if track.sightings.last.map({ now.timeIntervalSince($0) >= limits.spacing }) ?? true { track.sightings.append(now) }
            track.sightings.removeAll { now.timeIntervalSince($0) > limits.window }
            if track.sightings.count > limits.repeats * 2 { track.sightings.removeFirst(track.sightings.count - limits.repeats * 2) }
            if track.sightings.count >= limits.repeats, track.signalled.map({ now.timeIntervalSince($0) >= limits.cooldown }) ?? true {
                track.signalled = now
                signals.append(Signal(bundleID: bundleID, appName: appName, signature: signature, quote: line, count: track.sightings.count, first: track.sightings[0], last: now))
            }
            tracks[key] = track
        }
        if tracks.count > limits.tracked { evict(now: now) }
        return signals
    }

    /// Forgets everything seen, as when capture stops or settings turn the signal off.
    mutating func reset() { tracks = [:] }

    /// Drops the errors not seen within the window, then the least recent until `tracked` remain. O(tracked log tracked), and only when over the limit.
    private mutating func evict(now: Date) {
        let oldest = now.addingTimeInterval(-limits.window)
        tracks = tracks.filter { ($0.value.sightings.last ?? .distantPast) >= oldest || $0.value.signalled.map { now.timeIntervalSince($0) < limits.cooldown } ?? false }
        let extra = tracks.count - limits.tracked
        guard extra > 0 else { return }
        for key in tracks.sorted(by: { ($0.value.sightings.last ?? .distantPast) < ($1.value.sightings.last ?? .distantPast) }).prefix(extra).map(\.key) { tracks[key] = nil }
    }

    /// Lines that look like an error, whole as written and cut to `quoteLimit`. A phrase search over short lines is the only per-line work; a pattern runs only on a line
    /// holding one of its cue words.
    static func errorLines(in text: String, limit: Int) -> [String] {
        var found: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) where found.count < limit {
            guard lineRange.contains(raw.count) else { continue }
            let line = raw.lowercased()
            if (phrases.contains(where: line.contains) || status(in: line) != nil || matches(exitCode, line)) && !matches(clean, line) {
                found.append(String(DigestGrounding.collapse(String(raw)).prefix(quoteLimit)))
            }
        }
        return found
    }

    /// The error with what varies removed, so the same error on another line number or at another time is the same signature. An HTTP error keeps its status code.
    static func signature(of line: String) -> String {
        let lowered = line.lowercased()
        if let code = status(in: lowered) { return "http " + code }
        let stripped = digits.stringByReplacingMatches(in: lowered, range: NSRange(lowered.startIndex..., in: lowered), withTemplate: "#")
        return String(DigestGrounding.collapse(stripped).prefix(120))
    }

    private static func status(in line: String) -> String? {
        for shape in httpStatus where shape.cues.contains(where: line.contains) {
            if let match = shape.pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), let range = Range(match.range(at: 1), in: line) { return String(line[range]) }
        }
        return nil
    }

    private static func matches(_ shape: (cues: [String], pattern: NSRegularExpression), _ line: String) -> Bool {
        shape.cues.contains(where: line.contains) && matches(shape.pattern, line)
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
