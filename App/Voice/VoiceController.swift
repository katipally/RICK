import AppKit
import Observation
import RChat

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
    /// Words already heard when the session began, such as what followed "Hey Rick". They lead the transcript and what is sent.
    private var prefix = ""
    @ObservationIgnored private var queued: [(due: Double, bands: Bands)] = []
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var engine: (any TranscriberEngine)?
    @ObservationIgnored private var capture: Capture?
    @ObservationIgnored private var endpointer: Endpointer?
    @ObservationIgnored private var endpointTask: Task<Void, Never>?
    @ObservationIgnored private let makeCapture: () -> Capture?
    @ObservationIgnored private let makeEngine: () -> any TranscriberEngine
    @ObservationIgnored private let send: (String) -> Bool
    @ObservationIgnored private let noticeDuration: Duration
    @ObservationIgnored private let stopLimit: Duration

    /// `stopLimit` is how long finishing waits on the engine; the words streamed so far are sent when it runs out.
    init(makeEngine: @escaping () -> any TranscriberEngine,
         send: @escaping (String) -> Bool, capture: @escaping () -> Capture? = { nil }, noticeDuration: Duration = .seconds(3), stopLimit: Duration = .seconds(2)) {
        self.makeEngine = makeEngine; self.send = send; makeCapture = capture
        self.noticeDuration = noticeDuration; self.stopLimit = stopLimit
    }

    var isActive: Bool { phase != .idle }
    var transcript: String { spoken(finalized + partial) }

    /// The loudest per band among the band values due by `now`, or nil when none is. A tap buffer brings several at once; they are
    /// spaced out so the waveform plays them as they were heard. Not observed, so reading it never invalidates a view.
    func dueBands(at now: Double = VoiceController.now) -> Bands? {
        let due = queued.prefix { $0.due <= now }
        guard !due.isEmpty else { return nil }
        let loudest = due.reduce(Bands()) { pointwiseMax($0, $1.bands) }
        queued.removeFirst(due.count)
        return loudest
    }

    /// With `endpointing` the session ends by itself: it sends when the transcript has stayed quiet long enough, and closes silently when nothing is said.
    /// `seed` is words the person already said, which start the request.
    func begin(source: Source = .click, endpointing: Endpointer? = nil, seed: String = "") {
        guard phase == .idle || phase == .notice else { return }
        noticeTask?.cancel()
        self.source = source
        endpointer = endpointing
        displayID = Self.displayUnderMouse()
        capture = makeCapture()
        (finalized, partial, modelProgress, notice, noticeAction) = ("", "", nil, nil, nil)
        prefix = seed.trimmingCharacters(in: .whitespacesAndNewlines)
        queued.removeAll()
        phase = .preparing
        let engine = makeEngine()
        self.engine = engine
        session = Task { [weak self] in
            for await event in engine.start(locale: .current) {
                guard let self, !Task.isCancelled else { return }
                apply(event)
            }
            if let self, !Task.isCancelled, phase == .preparing || phase == .listening { fail(String(localized: "Voice input stopped unexpectedly.")) }
        }
        if endpointing != nil {
            endpointTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.endpointPoll)
                    guard let self, !Task.isCancelled else { return }
                    checkEndpoint()
                }
            }
        }
    }

    private func checkEndpoint() {
        guard phase == .listening, let endpointer else { return }
        switch endpointer.verdict() {
        case .listening: break
        case .endOfTurn, .tooLong: finish()
        case .noSpeech: cancel()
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
        endpointTask?.cancel()
        queued.removeAll()
        session?.cancel()
        let engine = engine
        self.engine = nil
        session = Task { [weak self, stopLimit] in
            let heard = await bounded(by: stopLimit, fallback: "") { await engine?.stop() ?? "" }
            guard let self, !Task.isCancelled else { return }
            let final = heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (final.isEmpty ? transcript : spoken(final)).trimmingCharacters(in: .whitespacesAndNewlines)
            // A transcript that never finalized may end mid-word ("yes..."), so it is good enough to send but never to answer a question.
            if text.isEmpty { show(String(localized: "Didn't catch that.")) }
            else if let capture = takeCapture() { if let line = capture.heard(spoken(final)) { show(line) } else { reset() } }
            else if send(text) { reset() }
            else { show(String(localized: "Couldn't send. Your words are in the composer.")) }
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
        case .listening: modelProgress = nil; phase = .listening; endpointer?.feed(transcript)
        case .partial(let text): partial = text; endpointer?.feed(transcript)
        case .final(let text): finalized = text; partial = ""; endpointer?.feed(transcript)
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

    private func spoken(_ words: String) -> String { prefix.isEmpty ? words : words.isEmpty ? prefix : prefix + " " + words }

    private func takeCapture() -> Capture? {
        defer { capture = nil }
        return capture
    }

    private func stopEngine() {
        endpointTask?.cancel()
        takeCapture()?.abandoned()
        session?.cancel()
        let engine = engine
        self.engine = nil
        Task { await engine?.stop() }
    }

    /// A notice with an action stays four times as long, so there is time to reach its button.
    private func show(_ message: String, action: NoticeAction? = nil) {
        (finalized, partial, prefix, modelProgress) = ("", "", "", nil)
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
        endpointTask?.cancel()
        noticeTask?.cancel()
        (finalized, partial, prefix, modelProgress, notice, noticeAction) = ("", "", "", nil, nil, nil)
        queued.removeAll()
        phase = .idle
    }

    private static let queueLimit = 16
    private static let endpointPoll = Duration.milliseconds(50)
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
