import AppKit
import Observation

/// One dictation session: starts the engine, streams the live transcript and speech bands for the notch,
/// and on finish sends what was heard. Every failure ends in a short notice, never a stuck state.
@MainActor @Observable
final class VoiceController {
    /// `preparing` covers permission and the speech model. `notice` shows `notice` briefly, then returns to idle.
    enum Phase: Equatable { case idle, preparing, listening, finishing, notice }

    /// Where a hold goes when it answers an approval instead of dictating: `heard` gets the words and returns a line to show when they did not settle it;
    /// `abandoned` runs when the hold ends without words, by Esc or by a failure.
    struct Capture {
        let heard: (String) -> String?
        let abandoned: () -> Void
    }

    /// `hold` ends with the key, so its pill carries no controls; `click` has no key to release.
    enum Source { case hold, click }

    private(set) var phase = Phase.idle
    private(set) var source = Source.click
    private(set) var modelProgress: Double?
    private(set) var notice: String?
    /// The display the session started on, so only that notch shows it.
    private(set) var displayID = CGMainDisplayID()
    private var finalized = ""
    private var partial = ""
    @ObservationIgnored private var queued: [(due: Double, bands: Bands)] = []
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var engine: (any TranscriberEngine)?
    @ObservationIgnored private var capture: Capture?
    @ObservationIgnored private let makeCapture: () -> Capture?
    @ObservationIgnored private let makeEngine: () -> any TranscriberEngine
    @ObservationIgnored private let isBusy: () -> Bool
    @ObservationIgnored private let send: (String) -> Bool
    @ObservationIgnored private let noticeDuration: Duration
    @ObservationIgnored private let stopLimit: Duration

    /// `stopLimit` is how long finishing waits on the engine; the words streamed so far are sent when it runs out.
    init(makeEngine: @escaping () -> any TranscriberEngine = { SpeechAnalyzerEngine() }, isBusy: @escaping () -> Bool,
         send: @escaping (String) -> Bool, capture: @escaping () -> Capture? = { nil }, noticeDuration: Duration = .seconds(3), stopLimit: Duration = .seconds(2)) {
        self.makeEngine = makeEngine; self.isBusy = isBusy; self.send = send; makeCapture = capture
        self.noticeDuration = noticeDuration; self.stopLimit = stopLimit
    }

    var isActive: Bool { phase != .idle }
    var transcript: String { finalized + partial }

    /// The loudest per band among the band values due by `now`, or nil when none is. A tap buffer brings several at once; they are
    /// spaced out so the waveform plays them as they were heard. Not observed, so reading it never invalidates a view.
    func dueBands(at now: Double = VoiceController.now) -> Bands? {
        let due = queued.prefix { $0.due <= now }
        guard !due.isEmpty else { return nil }
        let loudest = due.reduce(Bands()) { pointwiseMax($0, $1.bands) }
        queued.removeFirst(due.count)
        return loudest
    }

    func begin(source: Source = .click) {
        guard phase == .idle || phase == .notice else { return }
        noticeTask?.cancel()
        self.source = source
        displayID = Self.displayUnderMouse()
        capture = makeCapture()
        guard capture != nil || !isBusy() else { return show("Rick is busy. Try again in a moment.") }
        (finalized, partial, modelProgress, notice) = ("", "", nil, nil)
        queued.removeAll()
        phase = .preparing
        let engine = makeEngine()
        self.engine = engine
        session = Task { [weak self] in
            for await event in engine.start(locale: .current) {
                guard let self, !Task.isCancelled else { return }
                apply(event)
            }
            if let self, !Task.isCancelled, phase == .preparing || phase == .listening { fail("Voice input stopped unexpectedly.") }
        }
    }

    /// Sends what was heard. Releasing before the microphone is live just cancels.
    func finish() {
        switch phase {
        case .preparing: return cancel()
        case .listening: break
        default: return
        }
        phase = .finishing
        queued.removeAll()
        session?.cancel()
        let engine = engine
        self.engine = nil
        session = Task { [weak self, stopLimit] in
            let heard = await bounded(by: stopLimit, fallback: "") { await engine?.stop() ?? "" }
            guard let self, !Task.isCancelled else { return }
            let text = (heard.isEmpty ? transcript : heard).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { show("Didn't catch that.") }
            else if let capture = takeCapture() { if let line = capture.heard(text) { show(line) } else { reset() } }
            else if send(text) { reset() }
            else { show("Couldn't send. Your words are in the composer.") }
        }
    }

    func cancel() {
        guard phase != .idle else { return }
        stopEngine()
        reset()
    }

    private func apply(_ event: TranscriptEvent) {
        guard phase == .preparing || phase == .listening else { return }
        switch event {
        case .preparing(let fraction): modelProgress = fraction
        case .listening: modelProgress = nil; phase = .listening
        case .partial(let text): partial = text
        case .final(let text): finalized = text; partial = ""
        case .bands(let value):
            queued.append((max(Self.now, (queued.last?.due ?? 0) + BandAnalyzer.playoutSpacing), value))
            if queued.count > Self.queueLimit { queued.removeFirst() }
        case .failed(let message): fail(message)
        }
    }

    private func fail(_ message: String) {
        stopEngine()
        show(message)
    }

    private func takeCapture() -> Capture? {
        defer { capture = nil }
        return capture
    }

    private func stopEngine() {
        takeCapture()?.abandoned()
        session?.cancel()
        let engine = engine
        self.engine = nil
        Task { await engine?.stop() }
    }

    private func show(_ message: String) {
        (finalized, partial, modelProgress) = ("", "", nil)
        queued.removeAll()
        notice = message
        phase = .notice
        noticeTask?.cancel()
        noticeTask = Task { [weak self, noticeDuration] in
            try? await Task.sleep(for: noticeDuration)
            guard !Task.isCancelled else { return }
            self?.reset()
        }
    }

    private func reset() {
        noticeTask?.cancel()
        (finalized, partial, modelProgress, notice) = ("", "", nil, nil)
        queued.removeAll()
        phase = .idle
    }

    private static let queueLimit = 16
    nonisolated static var now: Double { ProcessInfo.processInfo.systemUptime }

    private static func displayUnderMouse() -> CGDirectDisplayID {
        let mouse = NSEvent.mouseLocation
        return (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.rickDisplayID ?? CGMainDisplayID()
    }
}
