import AppKit
import Observation
import RChat
import RHome

/// One dictation session: starts the engine, streams the live transcript and speech bands for the notch,
/// and on finish sends what was heard. Every failure ends in a short notice, never a stuck state.
@MainActor @Observable
final class VoiceController {
    /// `preparing` covers permission and the speech model. `notice` shows `notice` briefly, then returns to idle.
    enum Phase: Equatable { case idle, preparing, listening, finishing, notice }

    /// Where a hold goes when it answers an approval or a task's question instead of dictating: `heard` gets the words and returns a line to show when they did not settle it;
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
    private(set) var noticeAction: NoticeAction?
    /// The display the session started on, so only that notch shows it.
    private(set) var displayID = CGMainDisplayID()
    private var finalized = ""
    private var partial = ""
    @ObservationIgnored private var queued: [(due: Double, bands: Bands)] = []
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var engine: (any TranscriberEngine)?
    /// The engine a key press opened the microphone on, waiting to learn whether the press is a hold.
    @ObservationIgnored private var armed: (any TranscriberEngine)?
    /// The session's engine was listening before `begin`, so a release while it is still starting has audio to transcribe.
    @ObservationIgnored private var heardAhead = false
    @ObservationIgnored private var capture: Capture?
    /// A session ended without sending, by Esc, silence or a failure.
    @ObservationIgnored var onCancel: (() -> Void)?
    @ObservationIgnored var onCue: ((SoundCue) -> Void)?
    @ObservationIgnored private let makeCapture: () -> Capture?
    @ObservationIgnored private let interrupt: () -> Void
    @ObservationIgnored private let makeEngine: () -> any TranscriberEngine
    @ObservationIgnored private let send: (String) -> Bool
    @ObservationIgnored private let dictionary: () -> [String]
    @ObservationIgnored private let noticeDuration: Duration
    @ObservationIgnored private let stopLimit: Duration
    @ObservationIgnored private let listenLimit: Duration
    @ObservationIgnored private let silenceLimit: Duration
    @ObservationIgnored private var limits: Task<Void, Never>?
    @ObservationIgnored private var listeningSince = ContinuousClock.now
    @ObservationIgnored private var lastHeard = ContinuousClock.now

    /// The longest any session listens, so a stuck key or a forgotten mic button cannot keep the microphone open. Far past one spoken request.
    static let maxListen = Duration.seconds(120)
    /// A mic button session has no key to let go of, so this long with no new words ends it like Stop. Long enough to pause and think mid-request; not measured.
    static let clickSilence = Duration.seconds(8)

    /// `stopLimit` is how long finishing waits on the engine; the words streamed so far are sent when it runs out. `dictionary` is the person's spellings, applied to what was heard.
    /// `listenLimit` and `silenceLimit` count from the first audio, so a speech model download never runs them out.
    init(makeEngine: @escaping () -> any TranscriberEngine, dictionary: @escaping () -> [String] = { [] },
         send: @escaping (String) -> Bool, capture: @escaping () -> Capture? = { nil }, interrupt: @escaping () -> Void = {}, noticeDuration: Duration = .seconds(3), stopLimit: Duration = .milliseconds(1_500),
         listenLimit: Duration = VoiceController.maxListen, silenceLimit: Duration = VoiceController.clickSilence) {
        self.makeEngine = makeEngine; self.dictionary = dictionary; self.send = send; makeCapture = capture; self.interrupt = interrupt
        self.noticeDuration = noticeDuration; self.stopLimit = stopLimit; self.listenLimit = listenLimit; self.silenceLimit = silenceLimit
    }

    var isActive: Bool { phase != .idle }

    /// What the pill shows: listening only once audio is arriving. Preparing shows at once after a click, which has no key held to answer it, and after a hold only while the speech model downloads; otherwise the pill keeps its resting look.
    var pillPhase: Phase { phase == .preparing && modelProgress == nil && source == .hold ? .idle : phase }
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

    /// A key press that may become a hold opens the microphone, so the first words are kept. Only `begin(source: .hold)` takes that audio into a session; `discardAhead` throws it away unheard.
    func listenAhead() {
        guard armed == nil, phase == .idle || phase == .notice else { return }
        let engine = makeEngine()
        engine.listenAhead()
        armed = engine
    }

    func discardAhead() {
        guard let engine = armed else { return }
        armed = nil
        Task { await engine.discard() }
    }

    func begin(source: Source = .click) {
        guard phase == .idle || phase == .notice else { return discardAhead() }
        noticeTask?.cancel()
        self.source = source
        displayID = Self.displayUnderMouse()
        interrupt()
        capture = makeCapture()
        (finalized, partial, modelProgress, notice, noticeAction) = ("", "", nil, nil, nil)
        queued.removeAll()
        phase = .preparing
        onCue?(.listenStart)
        let engine: any TranscriberEngine
        if source == .hold, let armed { engine = armed; heardAhead = true } else { discardAhead(); engine = makeEngine(); heardAhead = false }
        armed = nil
        self.engine = engine
        session = Task { [weak self] in
            for await event in engine.start(locale: .current) {
                guard let self, !Task.isCancelled else { return }
                apply(event)
            }
            if let self, !Task.isCancelled, phase == .preparing || phase == .listening { fail(String(localized: "Voice input stopped unexpectedly.")) }
        }
    }

    /// Sends what was heard. Releasing before the microphone is live just cancels, unless it was already listening ahead of the hold and the speech model is ready: then what it kept is sent.
    func finish() { finish(note: nil) }

    /// `note` is shown once the words went out, so a session a limit ended does not just vanish.
    private func finish(note: String?) {
        switch phase {
        case .preparing: guard heardAhead, modelProgress == nil else { return cancel() }
        case .listening: break
        default: return
        }
        phase = .finishing
        limits?.cancel()
        queued.removeAll()
        session?.cancel()
        let engine = engine
        self.engine = nil
        session = Task { [weak self, stopLimit] in
            let heard = await bounded(by: stopLimit, fallback: "") { await engine?.stop() ?? "" }
            guard let self, !Task.isCancelled else { return }
            onCue?(.listenStop)
            let words = dictionary()
            let final = DictionaryCorrector.correct(heard.trimmingCharacters(in: .whitespacesAndNewlines), using: words)
            let text = DictionaryCorrector.correct((final.isEmpty ? transcript : final).trimmingCharacters(in: .whitespacesAndNewlines), using: words)
            // A transcript that never finalized may end mid-word ("yes..."), so it is good enough to send but never to answer a question.
            if text.isEmpty { onCancel?(); show(String(localized: "Didn't catch that.")) }
            else if let capture = takeCapture() { if let line = capture.heard(final) { show(line) } else { sent(note) } }
            else if send(text) { sent(note) }
            else { onCancel?(); show(String(localized: "Couldn't send. Your words are in the composer.")) }
        }
    }

    private func sent(_ note: String?) {
        if let note { show(note) } else { reset() }
    }

    /// Ends the session at `maxListen`, and a mic button session after `clickSilence` with no new words. Sleeps until the next deadline instead of polling.
    private func watchLimits() {
        limits?.cancel()
        (listeningSince, lastHeard) = (ContinuousClock.now, ContinuousClock.now)
        limits = Task { [weak self] in
            while let due = self?.nextLimit(), !Task.isCancelled {
                try? await Task.sleep(until: due)
            }
        }
    }

    /// When to look again, or nil once a limit has ended the session or it ended by itself.
    private func nextLimit() -> ContinuousClock.Instant? {
        guard phase == .listening else { return nil }
        let now = ContinuousClock.now, capped = listeningSince + listenLimit, quiet = lastHeard + silenceLimit
        if now >= capped { finish(note: String(localized: "Stopped after \(listenLimit.formatted(.units(width: .wide))). Sent what was heard.")); return nil }
        guard source == .click else { return capped }
        if now >= quiet { finish(note: String(localized: "Stopped after a pause. Sent what was heard.")); return nil }
        return min(capped, quiet)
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
        // A microphone change reports listening again mid-session; the limits keep counting from the first audio.
        case .listening:
            modelProgress = nil
            if phase != .listening { phase = .listening; watchLimits() }
        // Silence can repeat the same partial result, which is not new words.
        case .partial(let text):
            if text != partial { lastHeard = .now }
            partial = text
        case .final(let text): finalized = text; partial = ""; lastHeard = .now
        case .bands(let value):
            queued.append((max(Self.now, (queued.last?.due ?? 0) + BandAnalyzer.playoutSpacing), value))
            if queued.count > Self.queueLimit { queued.removeFirst() }
        case .failed(let message, let action): fail(message, action: action)
        }
    }

    private func fail(_ message: String, action: NoticeAction? = nil) {
        stopEngine()
        show(message, action: action)
    }

    private func takeCapture() -> Capture? {
        defer { capture = nil }
        return capture
    }

    private func stopEngine() {
        takeCapture()?.abandoned()
        onCancel?()
        limits?.cancel()
        session?.cancel()
        let engine = engine
        self.engine = nil
        Task { await engine?.discard() }
    }

    /// A notice with an action stays four times as long, so there is time to reach its button.
    func show(_ message: String, action: NoticeAction? = nil) {
        (finalized, partial, modelProgress) = ("", "", nil)
        queued.removeAll()
        notice = message
        noticeAction = action
        phase = .notice
        noticeTask?.cancel()
        noticeTask = Task { [weak self, duration = action == nil ? noticeDuration : noticeDuration * 4] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.reset()
        }
    }

    private func reset() {
        noticeTask?.cancel()
        (finalized, partial, modelProgress, notice, noticeAction) = ("", "", nil, nil, nil)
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

extension VoiceController.Capture {
    /// Where a spoken answer goes: a waiting approval first, then a background task's question, otherwise nil and the words go to the chat.
    @MainActor
    static func answering(approvals: VoiceApprovals, tasks: BackgroundTasks) -> VoiceController.Capture? {
        if let id = approvals.waitingID { return .init(heard: { approvals.heard($0, for: id) }, abandoned: { approvals.abandon(id) }) }
        guard let question = tasks.activeQuestion else { return nil }
        return .init(heard: { text in
            guard tasks.activeQuestion?.id == question.id else { return String(localized: "That was already answered.") }
            guard !text.isEmpty else { return String(localized: "Didn't catch that.") }
            tasks.answer(question.id, text: text)
            return nil
        }, abandoned: {})
    }
}
