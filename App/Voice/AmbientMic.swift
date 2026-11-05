@preconcurrency import AVFoundation
import Foundation
import Speech

enum AmbientEvent: Sendable, Equatable {
    /// One hop of audio: its speech bands, its loudest band in dB below full scale, and the seconds of audio since the microphone opened.
    case frame(Bands, loudness: Float, at: Double)
    /// Everything transcribed so far in the session `beginTranscribing` started.
    case heard(String)
    /// The microphone or the transcription cannot go on. The stream ends after this.
    case failed(String)
}

/// The seam that keeps the always-on microphone replaceable and fakeable.
protocol AmbientAudio: Sendable {
    /// Returns at once; the microphone opens in the background and the stream ends with `stop`.
    func start() -> AsyncStream<AmbientEvent>
    /// Starts an on-device transcription of the last couple of seconds and what follows. Ignored while one runs.
    func beginTranscribing()
    func endTranscribing()
    /// Releases the microphone. Safe to call before `start` finished, and more than once.
    func stop()
}

/// The most recent samples, overwritten in place, so listening never keeps a recording.
struct RollingAudio {
    private var samples: [Float]
    private var next = 0
    private(set) var count = 0
    /// Samples written since creation, which never wraps, so a reader can tell how many arrived after a point it noted.
    private(set) var written = 0

    init(capacity: Int) { samples = [Float](repeating: 0, count: max(capacity, 1)) }

    mutating func write(_ input: UnsafePointer<Float>, frames: Int) {
        let capacity = samples.count
        var source = input
        var left = frames
        written += frames
        if left > capacity { source += left - capacity; left = capacity }
        while left > 0 {
            let start = next
            let run = min(left, capacity - start)
            samples.withUnsafeMutableBufferPointer { ($0.baseAddress! + start).update(from: source, count: run) }
            source += run
            left -= run
            next = (start + run) % capacity
            count = min(count + run, capacity)
        }
    }

    /// The newest `wanted` samples, oldest first.
    func last(_ wanted: Int) -> [Float] {
        let take = min(max(wanted, 0), count), capacity = samples.count
        let start = (next - take + capacity) % capacity
        return (0 ..< take).map { samples[(start + $0) % capacity] }
    }
}

/// The microphone for `AmbientListener`: speech bands and loudness all the time, and a short on-device transcription only while one is asked for.
/// The shared engine's tap runs on an audio thread, so its handler touches locals and state behind `lock` only. The last two seconds of audio sit in memory and are overwritten; none is written anywhere.
final class AmbientMic: AmbientAudio, @unchecked Sendable {
    private static let preroll = 2.0
    private static let ringSeconds = 2.5

    private let audio: VoiceAudioEngine
    private let lock = NSLock()
    private var out: AsyncStream<AmbientEvent>.Continuation?
    private var mono: AVAudioFormat?
    private var ring: RollingAudio?
    private var feed: Feed?
    private var transcription: Task<Void, Never>?
    private var lease: AudioLease?
    private var stopped = false
    /// Seconds of audio seen, advanced only by the tap.
    private var clock = 0.0

    private struct Feed {
        let converter: AnalyzerInputConverter
        let builder: AsyncStream<AnalyzerInput>.Continuation
    }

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

    func beginTranscribing() {
        lock.withLock {
            guard transcription == nil, !stopped, let out else { return }
            transcription = Task { await transcribe(out: out) }
        }
    }

    func endTranscribing() {
        let (task, builder) = lock.withLock { () -> (Task<Void, Never>?, AsyncStream<AnalyzerInput>.Continuation?) in
            defer { transcription = nil; feed = nil }
            return (transcription, feed?.builder)
        }
        task?.cancel()
        builder?.finish()
    }

    func stop() {
        let out = lock.withLock { stopped = true; return self.out }
        endTranscribing()
        teardown()
        out?.finish()
    }

    private func open(_ out: AsyncStream<AmbientEvent>.Continuation) async throws {
        let mic = try await audio.listen { [weak self] format in self?.tap(for: format, out) ?? { _, _ in } }
        lock.withLock { lease = mic }
        // stop() may have run while setup was still going; it could not release a lease that did not exist yet.
        if lock.withLock({ stopped }) { teardown() }
    }

    /// Runs when the microphone opens and again if its sample rate changes, which starts the ring and the analysis over and ends a transcription fed at the old rate.
    private func tap(for format: AVAudioFormat, _ out: AsyncStream<AmbientEvent>.Continuation) -> InputHandler {
        let bands = BandAnalyzer(sampleRate: format.sampleRate)
        let replaced = lock.withLock { () -> Bool in
            defer { mono = format; ring = RollingAudio(capacity: Int(format.sampleRate * Self.ringSeconds)) }
            return mono != nil
        }
        if replaced { endTranscribing() }
        return { [weak self] buffer, _ in self?.tapped(buffer, bands, out) }
    }

    private func tapped(_ buffer: AVAudioPCMBuffer, _ bands: BandAnalyzer, _ out: AsyncStream<AmbientEvent>.Continuation) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        bands.process(samples, count: frames) { value in
            clock += Double(bands.hopSeconds)
            out.yield(.frame(value, loudness: bands.loudness, at: clock))
        }
        lock.withLock {
            ring?.write(samples, frames: frames)
            guard let feed, let mono, let chunk = Self.buffer(of: samples, frames: frames, format: mono) else { return }
            for item in (try? feed.converter.convert(chunk, at: nil)) ?? [] { feed.builder.yield(item) }
        }
    }

    private func transcribe(out: AsyncStream<AmbientEvent>.Continuation) async {
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        var analyzer: SpeechAnalyzer?
        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw VoiceError.unsupportedLocale }
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else { throw VoiceError.modelMissing }
            let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
            let context = AnalysisContext()
            context.contextualStrings[.general] = WakePhrase.hints
            let running = SpeechAnalyzer(inputSequence: inputs, modules: [transcriber], options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .lingering), analysisContext: context)
            analyzer = running
            try attach(converter, builder)
            // The results stream is not promised to end when this task is cancelled, so cancelling also ends the analysis, which ends the stream.
            try await withTaskCancellationHandler {
                var finalized = ""
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal { finalized += text; out.yield(.heard(finalized)) } else { out.yield(.heard(finalized + text)) }
                }
            } onCancel: { Task { await running.cancelAndFinishNow() } }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { out.yield(.failed(error.localizedDescription)) }
        }
        builder.finish()
        await analyzer?.cancelAndFinishNow()
    }

    /// Feeds the last two seconds first, so the words that made the microphone notice someone speaking are heard too, then everything the tap hears.
    /// The pre-roll is converted outside the lock so the tap never waits on it. What the tap wrote meanwhile is read back from the ring, round after round, and the tap takes over in the round that finds nothing new, so no audio is missed or heard twice.
    private func attach(_ converter: AnalyzerInputConverter, _ builder: AsyncStream<AnalyzerInput>.Continuation) throws {
        var seen: Int?
        while true {
            let (fresh, written, format) = try lock.withLock { () -> ([Float], Int, AVAudioFormat) in
                guard !Task.isCancelled, !stopped, let mono, let ring else { throw CancellationError() }
                let fresh = ring.last(seen.map { ring.written - $0 } ?? Int(mono.sampleRate * Self.preroll))
                if fresh.isEmpty { feed = Feed(converter: converter, builder: builder) }
                return (fresh, ring.written, mono)
            }
            guard !fresh.isEmpty else { return }
            seen = written
            let chunk = fresh.withUnsafeBufferPointer { pointer in pointer.baseAddress.flatMap { Self.buffer(of: $0, frames: pointer.count, format: format) } }
            if let chunk { for item in try converter.convert(chunk, at: nil) { builder.yield(item) } }
        }
    }

    private func teardown() {
        let mic = lock.withLock { let current = lease; lease = nil; return current }
        mic?.release()
    }

    private static func buffer(of samples: UnsafePointer<Float>, frames: Int, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)), let channel = chunk.floatChannelData?[0] else { return nil }
        chunk.frameLength = AVAudioFrameCount(frames)
        channel.update(from: samples, count: frames)
        return chunk
    }
}
