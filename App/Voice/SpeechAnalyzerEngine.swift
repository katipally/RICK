@preconcurrency import AVFoundation
import Foundation
import os
import Speech

/// On-device dictation with `SpeechAnalyzer` and `SpeechTranscriber`.
/// The microphone is the shared engine's tap, which runs on an audio thread, so its handler captures locals only. Shared state sits behind `lock`.
final class SpeechAnalyzerEngine: TranscriberEngine, @unchecked Sendable {
    private let audio: VoiceAudioEngine
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var lease: AudioLease?
    private var stopped = false
    private var finalized = ""
    private var volatile = ""
    private static let stopGrace = Duration.seconds(1)

    init(audio: VoiceAudioEngine) { self.audio = audio }

    func start(locale: Locale) -> AsyncStream<TranscriptEvent> {
        let (events, out) = AsyncStream<TranscriptEvent>.makeStream()
        let run = Task {
            do { try await run(locale: locale, out: out) }
            catch is CancellationError {}
            catch {
                teardownCapture()
                let (analyzer, input) = lock.withLock { (self.analyzer, self.input) }
                input?.finish()
                await analyzer?.cancelAndFinishNow()
                out.yield(.failed(error.localizedDescription))
            }
            out.finish()
        }
        lock.withLock { task = run }
        return events
    }

    @discardableResult
    func stop() async -> String {
        let (task, analyzer, input) = lock.withLock { stopped = true; return (self.task, self.analyzer, self.input) }
        teardownCapture()
        input?.finish()
        if analyzer == nil { task?.cancel() }
        // Finishing before any audio arrived leaves the results stream open forever, so the wait for it is bounded.
        await bounded(by: Self.stopGrace, fallback: ()) {
            try? await analyzer?.finalizeAndFinishThroughEndOfInput()
            await task?.value
        }
        task?.cancel()
        await analyzer?.cancelAndFinishNow()
        return lock.withLock { finalized + volatile }
    }

    private func run(locale: Locale, out: AsyncStream<TranscriptEvent>.Continuation) async throws {
        try await Self.authorize()
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        try await Self.installModel(for: transcriber, out: out)
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock { self.analyzer = analyzer; input = builder }
        try await analyzer.start(inputSequence: inputs)

        // The handler is made again if the input format changes, which the converter cannot follow.
        let formats = OSAllocatedUnfairLock(initialState: 0)
        let capture = try await audio.listen { format in
            let bands = BandAnalyzer(sampleRate: format.sampleRate)
            if formats.withLock({ $0 += 1; return $0 > 1 }) { out.yield(.failed(VoiceError.deviceChanged.localizedDescription)) }
            // The mic delivers about 100 ms per call whatever size is asked for, so `bands` windows each call finer.
            return { buffer, time in
                for item in (try? converter.convert(buffer, at: time)) ?? [] { builder.yield(item) }
                if let samples = buffer.floatChannelData?[0] { bands.process(samples, count: Int(buffer.frameLength)) { out.yield(.bands($0)) } }
            }
        }
        lock.withLock { lease = capture }
        // stop() may have run while setup was still awaiting; it could not release a lease that did not exist yet.
        if lock.withLock({ stopped }) { teardownCapture(); throw CancellationError() }
        out.yield(.listening)

        for try await result in transcriber.results {
            let text = String(result.text.characters)
            if result.isFinal {
                let all = lock.withLock { finalized += text; volatile = ""; return finalized }
                out.yield(.final(all))
            } else {
                lock.withLock { volatile = text }
                out.yield(.partial(text))
            }
        }
    }

    private func teardownCapture() {
        let capture = lock.withLock { let current = lease; lease = nil; return current }
        capture?.release()
    }

    private static func authorize() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined: if await !AVCaptureDevice.requestAccess(for: .audio) { throw VoiceError.micDenied }
        case .restricted: throw VoiceError.micRestricted
        default: throw VoiceError.micDenied
        }
    }

    private static func installModel(for transcriber: SpeechTranscriber, out: AsyncStream<TranscriptEvent>.Continuation) async throws {
        guard await AssetInventory.status(forModules: [transcriber]) != .installed,
              let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        let progress = Task {
            while !Task.isCancelled {
                out.yield(.preparing(request.progress.fractionCompleted))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { progress.cancel() }
        try await request.downloadAndInstall()
    }
}
