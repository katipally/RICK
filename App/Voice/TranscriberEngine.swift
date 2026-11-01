import Foundation

enum TranscriptEvent: Sendable, Equatable {
    /// The on-device speech model is downloading; the value is 0...1.
    case preparing(Double)
    /// The microphone is live.
    case listening
    /// The current unfinished guess, replacing the previous one.
    case partial(String)
    /// Everything finalized so far.
    case final(String)
    /// How loud each speech band is, about 47 times a second, in bursts as the mic hands over its buffers.
    case bands(Bands)
    /// The session cannot continue. The stream ends after this.
    case failed(String)
}

/// The seam that keeps speech recognition replaceable and fakeable.
protocol TranscriberEngine: Sendable {
    /// Returns at once; setup, permission and model download report through the stream, which ends with the session.
    func start(locale: Locale) -> AsyncStream<TranscriptEvent>
    /// Releases the microphone first, then finalizes. Safe to call before `start` finished, and more than once.
    @discardableResult func stop() async -> String
}

/// `work`'s result, or `fallback` once `limit` passes. Work that ignores cancellation is abandoned, never awaited.
func bounded<T: Sendable>(by limit: Duration, fallback: T, _ work: @escaping @Sendable () async -> T) async -> T {
    let (results, out) = AsyncStream<T>.makeStream()
    let job = Task { out.yield(await work()) }
    let timer = Task { try? await Task.sleep(for: limit); out.yield(fallback) }
    defer { job.cancel(); timer.cancel() }
    return await results.first { _ in true } ?? fallback
}

enum VoiceError: LocalizedError {
    case micDenied, micRestricted, noInput, deviceChanged, unsupportedLocale
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .micDenied: "Microphone access is off for Rick. Allow it in System Settings > Privacy & Security > Microphone."
        case .micRestricted: "Microphone access is restricted on this Mac."
        case .noInput: "No microphone is available."
        case .deviceChanged: "The microphone changed. Try again."
        case .unsupportedLocale: "This language is not supported for on-device dictation."
        case .captureFailed(let reason): "Rick could not start the microphone: \(reason)"
        }
    }
}
