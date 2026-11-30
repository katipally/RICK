@preconcurrency import AVFoundation
import Foundation
import os
import Speech

/// How loud the room is, 0 to 1, written from the audio thread and read by any frame or timer. Smoothed with a quick rise and a slower fall.
final class LevelMeter: Sendable {
    private let stored = OSAllocatedUnfairLock(initialState: Float(0))
    var value: Float { stored.withLock { $0 } }
    func set(_ raw: Float) { stored.withLock { $0 = max(raw, $0 * 0.82) } }
    func clear() { stored.withLock { $0 = 0 } }
}

enum VoiceFailure: LocalizedError, Equatable {
    case micDenied, noInput, speechUnavailable, unsupportedLocale

    var errorDescription: String? {
        switch self {
        case .micDenied: String(localized: "Allow the microphone for Rick in Settings to talk with it.")
        case .noInput: String(localized: "No microphone is available.")
        case .speechUnavailable: String(localized: "On-device speech recognition is not available on this iPhone.")
        case .unsupportedLocale: String(localized: "This language is not supported for on-device speech recognition.")
        }
    }
}

/// One microphone and one `SpeechAnalyzer` on this iPhone, from `start` until `stop`. The microphone has voice processing, so Rick's own voice is mostly cancelled out of what it hears.
/// Audio is converted on the tap's thread and fed to the analyzer; nothing is sent anywhere. What was heard accumulates until `commit` takes it, so one session carries any number of requests.
/// Results are placed by their audio time: one that ends at or before the last `commit` belongs to a request already taken and is dropped.
final class SpeechListener: @unchecked Sendable {
    enum Event: Sendable, Equatable {
        /// The speech model is downloading; the value is 0...1.
        case preparing(Double)
        case ready
        /// What was said since the last `commit`, finalized and unfinished words together.
        case text(String)
        /// The input route changed under the engine, so the session needs a fresh one.
        case configurationChanged
        case failed(String, needsSettings: Bool)
    }

    /// The converter is only ever used on the tap's thread.
    private final class Converter: @unchecked Sendable {
        let base: AnalyzerInputConverter
        init(_ base: AnalyzerInputConverter) { self.base = base }
    }

    private struct Heard {
        var finals = ""
        var volatile = ""
        var latest = 0.0
        var cutoff = 0.0
    }

    let meter = LevelMeter()
    private let lock = NSLock()
    private var heard = Heard()
    private var task: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var stopped = false
    /// Locales whose model this run has seen installed, so a new session does not ask the system again.
    private static let installed = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Returns at once; permission, the model download and failures report through the stream, which ends with the session.
    func start(locale: Locale) -> AsyncStream<Event> {
        let (events, out) = AsyncStream<Event>.makeStream()
        let run = Task { [self] in
            do { try await run(locale: locale, out: out) }
            catch is CancellationError {}
            catch {
                await teardown()
                out.yield(.failed(error.localizedDescription, needsSettings: (error as? VoiceFailure) == .micDenied))
            }
            out.finish()
        }
        lock.withLock { task = run }
        return events
    }

    /// Takes what was said since the last call, and leaves the next call to start after it.
    func commit() -> String {
        lock.withLock {
            let text = (heard.finals + heard.volatile).trimmingCharacters(in: .whitespacesAndNewlines)
            heard = Heard(cutoff: max(heard.cutoff, heard.latest))
            return text
        }
    }

    func stop() async {
        let task = lock.withLock { stopped = true; return self.task }
        task?.cancel()
        await teardown()
        meter.clear()
    }

    private func run(locale: Locale, out: AsyncStream<Event>.Continuation) async throws {
        guard await Self.microphoneAllowed() else { throw VoiceFailure.micDenied }
        let (transcriber, supported) = try await Self.transcriber(for: locale)
        try await Self.installModel(for: transcriber, locale: supported) { out.yield(.preparing($0)) }
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let base = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let converter = Converter(base)
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock { self.analyzer = analyzer; input = builder }
        try await analyzer.start(inputSequence: inputs)
        try Task.checkCancellation()
        try openMicrophone(converter: converter, into: builder, out: out)
        // stop() may have run while setup was awaiting, before there was an engine for it to release.
        if lock.withLock({ stopped }) { return await teardown() }
        out.yield(.ready)

        for try await result in transcriber.results {
            let words = String(result.text.characters)
            let end = result.range.end.seconds
            let text = lock.withLock { () -> String? in
                if end.isFinite {
                    guard end > heard.cutoff else { return nil }
                    heard.latest = max(heard.latest, end)
                }
                if result.isFinal { heard.finals += words; heard.volatile = "" } else { heard.volatile = words }
                return heard.finals + heard.volatile
            }
            if let text { out.yield(.text(text)) }
        }
    }

    private func openMicrophone(converter: Converter, into builder: AsyncStream<AnalyzerInput>.Continuation, out: AsyncStream<Event>.Continuation) throws {
        let engine = AVAudioEngine()
        // Echo cancellation is what lets the person cut in while Rick is speaking; without it Rick would hear itself.
        try? engine.inputNode.setVoiceProcessingEnabled(true)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceFailure.noInput }
        let meter = meter
        try engine.inputNode.installAudioTap(onBus: 0, bufferSize: 2048, format: format) { buffer, time in
            meter.set(Self.level(of: buffer))
            guard let items = try? converter.base.convert(AVAudioPCMBuffer(copying: buffer), at: time) else { return }
            for item in items { builder.yield(item) }
        }
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in out.yield(.configurationChanged) }
        lock.withLock { self.engine = engine; self.observer = observer }
        engine.prepare()
        try engine.start()
    }

    private func teardown() async {
        let (engine, observer, input, analyzer) = lock.withLock { () -> (AVAudioEngine?, (any NSObjectProtocol)?, AsyncStream<AnalyzerInput>.Continuation?, SpeechAnalyzer?) in
            defer { (self.engine, self.observer, self.input, self.analyzer) = (nil, nil, nil, nil) }
            return (self.engine, self.observer, self.input, self.analyzer)
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        input?.finish()
        await analyzer?.cancelAndFinishNow()
    }

    private static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .undetermined: await AVAudioApplication.requestRecordPermission()
        default: false
        }
    }

    /// Downloads the speech model for `locale` ahead of the first conversation, so that one starts at once. Throws `VoiceFailure` where on-device speech or the language is unsupported.
    static func prefetch(locale: Locale, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        let (transcriber, supported) = try await Self.transcriber(for: locale)
        try await installModel(for: transcriber, locale: supported, progress: progress)
    }

    private static func transcriber(for locale: Locale) async throws -> (SpeechTranscriber, Locale) {
        guard SpeechTranscriber.isAvailable else { throw VoiceFailure.speechUnavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceFailure.unsupportedLocale }
        return (SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: []), supported)
    }

    private static func installModel(for transcriber: SpeechTranscriber, locale: Locale, progress report: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        let key = locale.identifier
        if installed.withLock({ $0.contains(key) }) { return }
        if await AssetInventory.status(forModules: [transcriber]) == .installed { installed.withLock { _ = $0.insert(key) }; return }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        let progress = Task {
            while !Task.isCancelled {
                await report(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { progress.cancel() }
        try await request.downloadAndInstall()
        installed.withLock { _ = $0.insert(key) }
    }

    /// Loudness from 0 to 1 on a scale of 50 dB below full.
    private static func level(of buffer: AVReadOnlyAudioPCMBuffer) -> Float {
        guard case .float(let samples) = buffer.channelData(0), !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for index in samples.indices { sum += samples[index] * samples[index] }
        let decibels = 20 * log10(max((sum / Float(samples.count)).squareRoot(), 1e-5))
        return max(0, min(1, (decibels + 50) / 50))
    }
}
