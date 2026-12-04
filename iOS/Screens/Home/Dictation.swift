import AVFoundation
import Observation
import Speech

/// Speech to text for the message field, on this iPhone when the language supports it. The text arrives as the person talks and each update replaces the last.
/// The microphone and the audio session are held only while it listens.
@MainActor @Observable
final class Dictation {
    /// False where the device's language has no recognizer, so the field offers no microphone.
    static let isSupported = SFSpeechRecognizer() != nil

    /// What the composer shows, named as the Mac's `VoiceController.Phase`: `preparing` until the microphone is live (the permission prompt, the audio session), `finishing` while the last words settle.
    enum Phase { case idle, preparing, listening, finishing }

    private(set) var isListening = false
    private(set) var level: Float = 0
    private var isLive = false
    private var isFinishing = false
    private(set) var failure: String?
    /// Whether `failure` is a permission only Settings can grant.
    private(set) var needsSettings = false
    private var session: SpeechSession?
    private var onText: (@MainActor (String) -> Void)?
    private var heard = false

    var phase: Phase { isListening ? (isLive ? .listening : .preparing) : isFinishing ? .finishing : .idle }

    func start(onText: @escaping @MainActor (String) -> Void) {
        if isFinishing { cancel() }
        guard !isListening, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            if !isListening { failure = String(localized: "Dictation isn't available right now.") }
            return
        }
        dismissFailure()
        isListening = true
        heard = false
        self.onText = onText
        Task { [weak self] in
            guard let self else { return }
            guard await Self.authorized() else {
                isListening = false
                failure = String(localized: "Allow Microphone and Speech Recognition for Rick in Settings to dictate.")
                needsSettings = true
                return
            }
            guard isListening, session == nil else { return }
            let started = SpeechSession(recognizer: recognizer) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.session === event.session else { return }
                    switch event.kind {
                    case .text(let spoken):
                        self.heard = true
                        self.onText?(spoken)
                    case .level(let value):
                        self.level = value
                    case .end(let error):
                        self.session = nil
                        self.onText = nil
                        self.isListening = false
                        self.isLive = false
                        self.isFinishing = false
                        self.level = 0
                        if let error, !self.heard, !event.session.wasAsked, !Self.heardNothing(error) { self.failure = String(localized: "Dictation isn't available right now.") }
                    }
                }
            }
            session = started
            do {
                try await started.begin()
                if session === started, isListening { isLive = true }
            } catch {
                guard session === started else { return }
                session = nil
                self.onText = nil
                isListening = false
                isLive = false
                failure = String(localized: "Dictation isn't available right now.")
            }
        }
    }

    func dismissFailure() {
        failure = nil
        needsSettings = false
    }

    /// Stops listening and lets what was already said settle into its final wording.
    func stop() {
        isFinishing = isListening && session != nil
        isListening = false
        isLive = false
        level = 0
        session?.stop()
    }

    /// Stops at once and drops anything still on its way, for when the field is about to change under it.
    func cancel() {
        isListening = false
        isLive = false
        isFinishing = false
        level = 0
        session?.cancel()
        session = nil
        onText = nil
    }

    /// The recognizer's own way of ending a silent session, which is not a failure.
    private static func heardNothing(_ error: Error) -> Bool {
        (error as NSError).domain == "kAFAssistantErrorDomain" && (error as NSError).code == 1110
    }

    /// Asks only for what is not yet decided, so a returning person never sees a prompt. The authorization reply arrives off the main actor, hence the `@Sendable` closure.
    private static func authorized() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
            }
            guard status == .authorized else { return false }
        } else if SFSpeechRecognizer.authorizationStatus() != .authorized {
            return false
        }
        return await AVAudioApplication.requestRecordPermission()
    }
}

/// What a `SpeechSession` reports, tagged with the session so a late event from one that was replaced is ignored.
private struct SpeechEvent: Sendable {
    enum Kind: Sendable {
        case text(String)
        case level(Float)
        case end(Error?)
    }

    let session: SpeechSession
    let kind: Kind
}

/// One microphone and one recognition request, from `begin` until the last result. Its events come from audio and speech threads.
/// Everything that outlives a call holds the session weakly, because the dictation drops it on `cancel` while the recognizer still has a final callback on its way.
private final class SpeechSession: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let recognizer: SFSpeechRecognizer
    private let report: @Sendable (SpeechEvent) -> Void
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var observers: [any NSObjectProtocol] = []
    private var stopped = false
    private var asked = false

    /// Whether `stop` or `cancel` ended it, as opposed to the recognizer failing.
    var wasAsked: Bool { lock.withLock { asked } }

    init(recognizer: SFSpeechRecognizer, report: @escaping @Sendable (SpeechEvent) -> Void) {
        self.recognizer = recognizer
        self.report = report
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
    }

    /// Activates the audio session off the calling thread, then opens the microphone and the recognizer. A `stop` or `cancel` that lands first wins.
    func begin() async throws {
        guard !wasEnded else { return finish(nil) }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
            _ = try await audio.activate(options: [])
            guard !wasEnded else { return finish(nil) }
            let input = engine.inputNode
            try input.installAudioTap(onBus: 0, bufferSize: 2048, format: input.outputFormat(forBus: 0)) { [weak self] buffer, _ in
                guard let self else { return }
                request.append(AVAudioPCMBuffer(copying: buffer))
                report(SpeechEvent(session: self, kind: .level(Self.level(of: buffer))))
            }
            engine.prepare()
            try engine.start()
            guard !wasEnded else {
                input.removeTap(onBus: 0)
                engine.stop()
                return finish(nil)
            }
        } catch {
            teardown()
            throw error
        }
        let center = NotificationCenter.default
        let interrupted: @Sendable (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            stop()
            finish(nil)
        }
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil, using: interrupted),
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: interrupted),
        ]
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result { report(SpeechEvent(session: self, kind: .text(result.bestTranscription.formattedString))) }
            if error != nil || result?.isFinal == true {
                teardown()
                finish(error)
            }
        }
    }

    /// Closes the microphone and tells the recognizer no more speech is coming, so it finishes.
    func stop() {
        lock.withLock { asked = true }
        teardown()
        request.endAudio()
    }

    func cancel() {
        lock.withLock { asked = true }
        teardown()
        task?.cancel()
    }

    private var wasEnded: Bool { lock.withLock { stopped } }

    private func finish(_ error: Error?) {
        report(SpeechEvent(session: self, kind: .end(error)))
    }

    private func teardown() {
        let wasLive = lock.withLock { defer { stopped = true }; return !stopped }
        guard wasLive else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        Task { _ = try? await AVAudioSession.sharedInstance().deactivate(options: .notifyOthersOnDeactivation) }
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
