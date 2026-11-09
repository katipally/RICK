@preconcurrency import AVFoundation
import Foundation

enum AmbientEvent: Sendable, Equatable {
    /// One hop of audio: its speech bands, its loudest band in dB below full scale, and the seconds of audio since the microphone opened.
    case frame(Bands, loudness: Float, at: Double)
    /// The microphone cannot go on. The stream ends after this.
    case failed(String)
}

/// The seam that keeps the always-on microphone replaceable and fakeable.
protocol AmbientAudio: Sendable {
    /// Returns at once; the microphone opens in the background and the stream ends with `stop`.
    func start() -> AsyncStream<AmbientEvent>
    /// Releases the microphone. Safe to call before `start` finished, and more than once.
    func stop()
}

/// The microphone for `AmbientListener`: speech bands and loudness all the time. No audio is kept or transcribed.
/// The shared engine's tap runs on an audio thread, so its handler touches locals and state behind `lock` only.
final class AmbientMic: AmbientAudio, @unchecked Sendable {
    private let audio: VoiceAudioEngine
    private let lock = NSLock()
    private var out: AsyncStream<AmbientEvent>.Continuation?
    private var lease: AudioLease?
    private var stopped = false
    /// Seconds of audio seen, advanced only by the tap.
    private var clock = 0.0

    init(audio: VoiceAudioEngine) { self.audio = audio }

    func start() -> AsyncStream<AmbientEvent> {
        let (events, out) = AsyncStream<AmbientEvent>.makeStream()
        lock.withLock { self.out = out }
        Task {
            do { try await open(out) }
            catch {
                teardown()
                out.yield(.failed(error.localizedDescription))
                out.finish()
            }
        }
        return events
    }

    func stop() {
        let out = lock.withLock { stopped = true; return self.out }
        teardown()
        out?.finish()
    }

    private func open(_ out: AsyncStream<AmbientEvent>.Continuation) async throws {
        let mic = try await audio.listen { [weak self] format in self?.tap(for: format, out) ?? { _, _ in } }
        lock.withLock { lease = mic }
        // stop() may have run while setup was still going; it could not release a lease that did not exist yet.
        if lock.withLock({ stopped }) { teardown() }
    }

    /// Runs when the microphone opens and again if its sample rate changes, which starts the analysis over.
    private func tap(for format: AVAudioFormat, _ out: AsyncStream<AmbientEvent>.Continuation) -> InputHandler {
        let bands = BandAnalyzer(sampleRate: format.sampleRate)
        return { [weak self] buffer, _ in self?.tapped(buffer, bands, out) }
    }

    private func tapped(_ buffer: AVAudioPCMBuffer, _ bands: BandAnalyzer, _ out: AsyncStream<AmbientEvent>.Continuation) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        bands.process(samples, count: Int(buffer.frameLength)) { value in
            clock += Double(bands.hopSeconds)
            out.yield(.frame(value, loudness: bands.loudness, at: clock))
        }
    }

    private func teardown() {
        let mic = lock.withLock { let current = lease; lease = nil; return current }
        mic?.release()
    }
}
