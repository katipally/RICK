import Foundation

/// Decides when a spoken request is over: words were heard, then nothing new was said and the room stayed quiet.
/// Pure state fed by the recognizer's text and the microphone's level, so any surface that listens can share the rule.
public struct UtteranceEndpoint: Sendable {
    /// Quiet needed after words that do not end a sentence. Long enough to pause mid-thought; not measured.
    public static let silence = Duration.milliseconds(1_300)
    /// Quiet needed after words that end in `.`, `?` or `!`. Not measured.
    public static let sentenceSilence = Duration.milliseconds(800)
    /// The longest one request runs before it is cut, so a noisy room cannot hold a turn open forever.
    public static let longest = Duration.seconds(90)
    /// Loudness, 0 to 1 on a scale of 50 dB below full, above which the person is taken to be still talking. Not measured.
    public static let loud: Float = 0.45

    private var text = ""
    private var began: ContinuousClock.Instant?
    private var lastActivity: ContinuousClock.Instant?

    public init() {}

    public var hasWords: Bool { text.contains { $0.isLetter || $0.isNumber } }

    /// The request so far, which restarts the quiet whenever it changes.
    public mutating func hear(_ words: String, at now: ContinuousClock.Instant = .now) {
        guard words != text else { return }
        text = words
        guard hasWords else { return }
        began = began ?? now
        lastActivity = now
    }

    /// Loud sound after words keeps the request open even when the recognizer has nothing new yet.
    public mutating func hear(level: Float, at now: ContinuousClock.Instant = .now) {
        if hasWords, level >= Self.loud { lastActivity = now }
    }

    public func isComplete(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let began, let lastActivity else { return false }
        if now - began >= Self.longest { return true }
        let ended = text.trimmingCharacters(in: .whitespacesAndNewlines).last.map { ".?!".contains($0) } ?? false
        return now - lastActivity >= (ended ? Self.sentenceSilence : Self.silence)
    }

    public mutating func reset() { self = UtteranceEndpoint() }
}
