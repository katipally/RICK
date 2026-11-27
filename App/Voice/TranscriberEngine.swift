import Foundation
import RComputer

enum TranscriptEvent: Sendable, Equatable {
    /// The on-device speech model is downloading; the value is 0...1.
    case preparing(Double)
    /// Audio is arriving from the microphone.
    case listening
    /// The current unfinished guess, replacing the previous one.
    case partial(String)
    /// Everything finalized so far.
    case final(String)
    /// How loud each speech band is, about 47 times a second, in bursts as the mic hands over its buffers.
    case bands(Bands)
    /// The session cannot continue. The stream ends after this. `action` is what the person can do about it.
    case failed(String, NoticeAction? = nil)

    /// `error` as the pill says it: a refused microphone is a short line with the way to allow it, since its full explanation does not fit.
    static func failure(of error: Error) -> TranscriptEvent {
        guard case VoiceError.micDenied = error else { return .failed(error.localizedDescription) }
        return .failed(String(localized: "Mic access off"), .microphoneSettings)
    }
}

/// A button a notice offers, which opens `url` to fix what the notice names. `help` is the full explanation behind its short line.
struct NoticeAction: Sendable, Equatable {
    let title: String
    let help: String
    let url: URL

    static var microphoneSettings: NoticeAction {
        NoticeAction(title: String(localized: "Open Settings"), help: VoiceError.micDenied.localizedDescription,
                     url: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }
}

/// The seam that keeps speech recognition replaceable and fakeable.
protocol TranscriberEngine: Sendable {
    /// Returns at once; setup, permission and model download report through the stream, which ends with the session.
    func start(locale: Locale) -> AsyncStream<TranscriptEvent>
    /// Releases the microphone first, then finalizes what was heard, including what `listenAhead` kept. Safe to call before `start` finished, and more than once.
    @discardableResult func stop() async -> String
    /// Opens the microphone before `start` and keeps what it hears in memory, so words said while the session starts are not lost. Nothing is transcribed until `start`.
    func listenAhead()
    /// Releases the microphone and throws away everything heard, transcribed or not.
    func discard() async
}

extension TranscriberEngine {
    func listenAhead() {}
    func discard() async { await stop() }
}

/// `work`'s result, or `fallback` once `limit` passes. Work that ignores cancellation is abandoned, never awaited.
func bounded<T: Sendable>(by limit: Duration, fallback: T, _ work: @escaping @Sendable () async -> T) async -> T {
    (try? await timeboxed(limit, message: "Gave up after \(limit).") { await work() }) ?? fallback
}

enum VoiceError: LocalizedError, Equatable {
    case micDenied, micRestricted, noInput, deviceChanged, unsupportedLocale, modelMissing
    /// The wake word never asks for the microphone itself, so a first talk session has to.
    case micNotAsked
    case speechUnavailable
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .micNotAsked: String(localized: "Rick has not asked for the microphone yet. Hold the talk key once to allow it.")
        case .speechUnavailable: String(localized: "On-device speech recognition is not available on this Mac.")
        case .micDenied: String(localized: "Microphone access is off for Rick. Allow it in System Settings > Privacy & Security > Microphone.")
        case .micRestricted: String(localized: "Microphone access is restricted on this Mac.")
        case .noInput: String(localized: "No microphone is available.")
        case .deviceChanged: String(localized: "The microphone changed. Try again.")
        case .unsupportedLocale: String(localized: "This language is not supported for on-device dictation.")
        case .modelMissing: String(localized: "The speech model is not on this Mac yet. Hold the talk key once to download it.")
        case .captureFailed(let reason): String(localized: "Rick could not start the microphone: \(reason)")
        }
    }
}
