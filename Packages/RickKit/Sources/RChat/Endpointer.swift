import Foundation

/// Decides when a hands-free turn is over from the transcript alone. Time comes in, so it is testable and has no timer of its own.
/// The first `feed` starts the clock, so feed an empty transcript when the microphone goes live.
public struct Endpointer: Sendable {
    public enum Verdict: Equatable, Sendable { case listening, endOfTurn, noSpeech, tooLong }

    private let quiet: Duration
    private let noSpeech: Duration
    private let maxTurn: Duration
    private var transcript = ""
    private var started: ContinuousClock.Instant?
    private var changed: ContinuousClock.Instant?

    /// `quiet` is how long a non-empty transcript must stay unchanged to end the turn. `noSpeech` is how long to wait for the first word.
    public init(quiet: Duration = .milliseconds(850), noSpeech: Duration = .seconds(10), maxTurn: Duration = .seconds(60)) {
        self.quiet = quiet; self.noSpeech = noSpeech; self.maxTurn = maxTurn
    }

    public mutating func feed(_ heard: String, at now: ContinuousClock.Instant = .now) {
        started = started ?? now
        let words = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words != transcript || changed == nil else { return }
        transcript = words
        changed = now
    }

    public func verdict(at now: ContinuousClock.Instant = .now) -> Verdict {
        guard let started, let changed else { return .listening }
        if transcript.isEmpty { return now - started >= noSpeech ? .noSpeech : .listening }
        if now - changed >= quiet { return .endOfTurn }
        return now - started >= maxTurn ? .tooLong : .listening
    }
}
