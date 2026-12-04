@preconcurrency import AVFoundation
import Foundation
import os
import Speech

/// The microphone's buffers, kept in memory until the transcriber takes over and handed on in order, then passed straight through. At most `limit` seconds are held, oldest dropped first.
/// The relay's task feeds it while another thread attaches, so every call runs under one lock and a live handler runs inside it.
final class PreRoll: @unchecked Sendable {
    /// The hold threshold plus a cold engine start, with room to spare.
    static let limit = 5.0

    private let lock = NSLock()
    private let limit: Double
    private var held: [(buffer: AVAudioPCMBuffer, time: AVAudioTime)] = []
    private var heldSeconds = 0.0
    private var live: InputHandler?

    init(limit: Double = PreRoll.limit) { self.limit = limit }

    func receive(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        lock.withLock {
            if let live { return live(buffer, time) }
            guard buffer.frameLength > 0, let copy = buffer.copied() else { return }
            held.append((copy, time))
            heldSeconds += copy.seconds
            while heldSeconds > limit, held.count > 1 { heldSeconds -= held.removeFirst().buffer.seconds }
        }
    }

    /// Gives `live` everything held, then every buffer after it.
    func attach(_ live: @escaping InputHandler) {
        lock.withLock {
            for item in held { live(item.buffer, item.time) }
            held = []
            heldSeconds = 0
            self.live = live
        }
    }

    /// Drops what is held and stops passing buffers on.
    func clear() {
        lock.withLock { held = []; heldSeconds = 0; live = nil }
    }
}

private extension AVAudioPCMBuffer {
    var seconds: Double { Double(frameLength) / format.sampleRate }

    func copied() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength), let source = floatChannelData, let target = copy.floatChannelData else { return nil }
        copy.frameLength = frameLength
        for channel in 0..<Int(format.channelCount) { target[channel].update(from: source[channel], count: Int(frameLength)) }
        return copy
    }
}

/// On-device dictation with `SpeechAnalyzer` and `SpeechTranscriber`.
/// The microphone is the shared engine's tap, which runs on an audio thread and only copies into `relay`; the pre-roll, conversion and waveform run on the relay's task. Shared state sits behind `lock`.
/// `listenAhead` opens the microphone into `preRoll` on a bare key press; nothing is converted or transcribed until `start` attaches the analyzer, and `discard` drops it unheard.
final class SpeechAnalyzerEngine: TranscriberEngine, @unchecked Sendable {
    private let audio: VoiceAudioEngine
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var lease: AudioLease?
    private var relay: AudioRelay?
    private var microphone: Task<Void, any Error>?
    private let session = OSAllocatedUnfairLock<AsyncStream<TranscriptEvent>.Continuation?>(initialState: nil)
    /// The microphone was already open when this session asked for it, so letting go of it early leaves the warm engine alone.
    private var wasWarm = false
    private var stopped = false
    private var discarded = false
    private var analyzerStarted = false
    private var analyzerEnded = false
    private let preRoll = PreRoll()
    private let formats = OSAllocatedUnfairLock(initialState: 0)
    private var finalized = ""
    private var volatile = ""
    /// How long a release waits for the last words to finalize before the volatile guess is used, and how long when the analyzer is still loading its model. Not measured.
    private static let stopGrace = Duration.milliseconds(250)
    private static let coldStopGrace = Duration.seconds(1)
    /// Locales whose model this run has seen installed, so a hold does not ask the system again. Cleared for a locale when the analyzer fails to start.
    private static let installed = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Words to favour. `SpeechTranscriber` ignores contextual strings, so a session with any runs on `DictationTranscriber`, which honours them.
    let vocabulary: [String]

    init(audio: VoiceAudioEngine, vocabulary: [String] = []) { self.audio = audio; self.vocabulary = vocabulary }

    func start(locale: Locale) -> AsyncStream<TranscriptEvent> {
        let (events, out) = AsyncStream<TranscriptEvent>.makeStream()
        session.withLock { $0 = out }
        let run = Task {
            do { try await run(locale: locale, out: out) }
            catch is CancellationError {}
            catch {
                await teardownCapture()
                preRoll.clear()
                Self.installed.withLock { $0.removeAll() }
                let input = lock.withLock { self.input }
                input?.finish()
                await cancelAnalyzer()
                out.yield(.failure(of: error))
            }
            out.finish()
        }
        lock.withLock { task = run }
        return events
    }

    @discardableResult
    func stop() async -> String {
        let (task, analyzer, input, started) = lock.withLock { stopped = true; return (self.task, self.analyzer, self.input, analyzerStarted) }
        await teardownCapture()
        input?.finish()
        // An analyzer still starting finalizes itself once it is up, so a release during a cold start still transcribes what was heard.
        // Finishing before any audio arrived leaves the results stream open forever, so the wait for it is bounded, and what was only a volatile guess is returned.
        await bounded(by: started ? Self.stopGrace : Self.coldStopGrace, fallback: ()) {
            if started { do { try await analyzer?.finalizeAndFinishThroughEndOfInput(); self.lock.withLock { self.analyzerEnded = true } } catch {} }
            await task?.value
        }
        task?.cancel()
        await cancelAnalyzer()
        preRoll.clear()
        return lock.withLock { finalized + volatile }
    }

    func discard() async {
        let (task, input, neverStarted, warm) = lock.withLock { stopped = true; discarded = true; return (self.task, self.input, self.task == nil, wasWarm) }
        await teardownCapture()
        preRoll.clear()
        input?.finish()
        task?.cancel()
        await cancelAnalyzer()
        if neverStarted, !warm { await audio.coolDown() }
    }

    /// A press that may become a hold opens the microphone the session keeps. It has voice processing while Rick speaks or a spoken reply is under way, since speech can start or resume in the moment before the hold stops it and would otherwise be transcribed; otherwise it is plain, so it shares the wake word's microphone without a restart.
    func listenAhead() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        _ = openMicrophone(echo: .whileSpeaking)
    }

    /// Opens the microphone once. Its buffers go through `relay` to `preRoll`, which holds them until the analyzer is ready.
    private func openMicrophone(echo: EchoNeed) -> Task<Void, any Error> {
        lock.withLock {
            if let microphone { return microphone }
            let opening = Task {
                let warm = await audio.hasMicrophone
                guard lock.withLock({ wasWarm = warm; return !stopped }) else { return }
                let capture = try await audio.listen(echo: echo) { [self, preRoll, formats, session] format in
                    // The handler is made again if the input format changes, which the converter cannot follow.
                    if formats.withLock({ $0 += 1; return $0 > 1 }) { session.withLock { $0 }?.yield(.failed(VoiceError.deviceChanged.localizedDescription)) }
                    guard let made = AudioRelay(format: format, priority: .userInitiated, process: { buffer, time in preRoll.receive(buffer, time) }) else {
                        session.withLock { $0 }?.yield(.failed(VoiceError.noInput.localizedDescription))
                        return { _, _ in }
                    }
                    let replaced = lock.withLock { let old = relay; relay = made; return old }
                    if let replaced { Task { await replaced.close() } }
                    return made.push
                }
                lock.withLock { lease = capture }
                // stop() may have run while setup was still awaiting; it could not release a lease that did not exist yet.
                // A discard that ran then cooled an engine this lease had not yet restarted, so the cooling is asked again.
                let (stopped, coolDown) = lock.withLock { (stopped, discarded && !wasWarm) }
                if stopped { await teardownCapture() }
                if coolDown { await audio.coolDown() }
            }
            microphone = opening
            return opening
        }
    }

    private func run(locale: Locale, out: AsyncStream<TranscriptEvent>.Continuation) async throws {
        try await Self.authorize()
        if vocabulary.isEmpty {
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceError.unsupportedLocale }
            let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
            try await run(transcriber, locale: supported, context: nil, out: out) { String($0.text.characters) }
        } else {
            guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceError.unsupportedLocale }
            let transcriber = DictationTranscriber(locale: supported, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults], attributeOptions: [])
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try await run(transcriber, locale: supported, context: context, out: out) { String($0.text.characters) }
        }
    }

    private func run<Module: LocaleDependentSpeechModule>(_ transcriber: Module, locale supported: Locale, context: AnalysisContext?, out: AsyncStream<TranscriptEvent>.Continuation,
                                                           text: @escaping (Module.Result) -> String) async throws {
        try await Self.installModel(for: transcriber, locale: supported) { out.yield(.preparing($0)) }
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock { self.analyzer = analyzer; input = builder }
        if let context { try await analyzer.setContext(context) }

        // The microphone may already be open from `listenAhead`; otherwise it starts now, while the analyzer loads its model. What it hears waits in `preRoll` until the analyzer takes it.
        let microphone = openMicrophone(echo: .whileSpeaking)
        if formats.withLock({ $0 }) > 1 { throw VoiceError.deviceChanged }
        preRoll.attach(Self.feed(converter: converter, into: builder, out: out))
        try await analyzer.start(inputSequence: inputs)
        try await microphone.value
        let (discarded, finishing) = lock.withLock { analyzerStarted = true; return (discarded, stopped) }
        // stop() may have run while setup was still awaiting; it could not finalize an analyzer that was not up yet.
        if discarded { await teardownCapture(); await cancelAnalyzer(); throw CancellationError() }
        if finishing {
            builder.finish()
            Task {
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                lock.withLock { analyzerEnded = true }
            }
        }

        for try await result in transcriber.results {
            let text = text(result)
            if result.isFinal {
                let all = lock.withLock { finalized += text; volatile = ""; return finalized }
                out.yield(.final(all))
            } else {
                lock.withLock { volatile = text }
                out.yield(.partial(text))
            }
        }
    }

    /// Buffers in a row that may fail to convert before the session is called failed. The mic hands over about 100 ms per call, so this is about two seconds; not measured.
    private static let conversionFailureLimit = 20

    /// The live handler, run on the relay's task: converts each buffer for the analyzer, feeds the waveform, and says the microphone is delivering when the first one arrives.
    private static func feed(converter: AnalyzerInputConverter, into builder: AsyncStream<AnalyzerInput>.Continuation, out: AsyncStream<TranscriptEvent>.Continuation) -> InputHandler {
        var bands: BandAnalyzer?
        var delivering = false
        var failures = 0
        return { buffer, time in
            guard buffer.frameLength > 0 else { return }
            if !delivering { delivering = true; out.yield(.listening) }
            do {
                for item in try converter.convert(buffer, at: time) { builder.yield(item) }
                failures = 0
            } catch {
                failures += 1
                if failures == Self.conversionFailureLimit { out.yield(.failed(VoiceError.captureFailed(error.localizedDescription).localizedDescription)) }
            }
            // The mic delivers about 100 ms per call whatever size is asked for, so `bands` windows each call finer.
            let analyzer = bands ?? BandAnalyzer(sampleRate: buffer.format.sampleRate)
            bands = analyzer
            if let samples = buffer.floatChannelData?[0] { analyzer.process(samples, count: Int(buffer.frameLength)) { out.yield(.bands($0)) } }
        }
    }

    /// Cancels the analyzer once, and not at all after it finished by itself: cancelling a finished analyzer is a logged misuse.
    private func cancelAnalyzer() async {
        let analyzer = lock.withLock { () -> SpeechAnalyzer? in
            guard !analyzerEnded, let analyzer = self.analyzer else { return nil }
            analyzerEnded = true
            return analyzer
        }
        await analyzer?.cancelAndFinishNow()
    }

    /// Lets go of the microphone, then waits for what the relay already took to reach the pre-roll, so a stop still transcribes the last words.
    private func teardownCapture() async {
        let (capture, relay) = lock.withLock { let current = lease; lease = nil; return (current, self.relay) }
        capture?.release()
        await relay?.close()
    }

    private static func authorize() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined: if await !AVCaptureDevice.requestAccess(for: .audio) { throw VoiceError.micDenied }
        case .restricted: throw VoiceError.micRestricted
        default: throw VoiceError.micDenied
        }
    }

    /// Downloads the model a first hold would, calling `report` with its progress. Nothing happens when it is already installed.
    static func installModel(for transcriber: some SpeechModule, locale: Locale, report: @escaping @Sendable (Double) -> Void) async throws {
        let key = "\(type(of: transcriber)) \(locale.identifier)"
        if installed.withLock({ $0.contains(key) }) { return }
        if await AssetInventory.status(forModules: [transcriber]) == .installed { installed.withLock { _ = $0.insert(key) }; return }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        let progress = Task {
            while !Task.isCancelled {
                report(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { progress.cancel() }
        try await request.downloadAndInstall()
        installed.withLock { _ = $0.insert(key) }
    }

    /// The speech model "Hey Rick" listens with, which the wake word never downloads itself.
    static func installWakeModel(report: @escaping @Sendable (Double) -> Void) async throws {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw VoiceError.unsupportedLocale }
        try await installModel(for: SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: []), locale: locale, report: report)
    }
}
