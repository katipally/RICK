import Foundation
import Observation
import RCore

/// Speaks text. A new `speak` replaces whatever is being said, so a reply never talks over a read-back.
/// `enqueue` is the other way in: it adds a line behind the ones already queued, and the output makes it while the line before is still playing, so a streamed reply has no gaps.
/// Implementations are observable, so `isSpeaking` and `level` can drive a view.
@MainActor
public protocol SpeechOutput: AnyObject, Sendable {
    /// True when the text was said to its end. False when it was cut off or this Mac could not speak it.
    func speak(_ text: String) async -> Bool
    func enqueue(_ text: String)
    /// Returns once everything queued was said to its end, or at once when nothing is queued. False when it was cut off or this Mac could not speak it.
    func drained() async -> Bool
    func stop()
    /// True from the moment a line is queued until the last one was said or cut off.
    var isSpeaking: Bool { get }
    /// How loud Rick is right now, smoothed, from 0 to 1.
    var level: Float { get }
}

/// Reads each approval back and takes a spoken answer through the same approver as the notch and the command line.
/// The first answer wins, so a late spoken one is stale. Voice only ever allows once, and only after the whole read-back was heard.
@MainActor @Observable
public final class VoiceApprovals {
    public enum Status: Equatable, Sendable { case idle, reading(String), waiting(String, until: Date) }

    public private(set) var status = Status.idle { didSet { if status == .idle { exchange = nil } } }
    /// What the card of `request` shows of the spoken exchange: what Rick said, and what it heard once the person spoke.
    public private(set) var exchange: (request: ApprovalRequest, said: String, heard: String?)?
    private let approver: Approver
    private let speech: any SpeechOutput
    private let canHear: () -> Bool
    private let micFree: () -> Bool
    private let keyLabel: () -> String
    private let window: Duration
    private let recheck: Duration
    @ObservationIgnored private var queue: [PendingApproval] = []
    @ObservationIgnored private var current: String?
    @ObservationIgnored private var mayApprove = false
    @ObservationIgnored private var reasked = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var waiter: Task<Void, Never>?

    /// `canHear` is true only when voice is on and the microphone and speech recognition can work, so nothing is read when no answer could come back.
    /// `micFree` is false while a session is listening, so a read-back never plays into it. A read-back that cannot start yet waits, checked every `recheck`.
    /// Listening for a request stops `window` after its read-back; the request itself stays open for the other surfaces until they answer or it expires.
    public init(approver: Approver, speech: any SpeechOutput, canHear: @escaping () -> Bool, micFree: @escaping () -> Bool = { true }, keyLabel: @escaping () -> String,
                window: Duration = .seconds(25), recheck: Duration = .milliseconds(250)) {
        self.approver = approver; self.speech = speech; self.canHear = canHear; self.micFree = micFree; self.keyLabel = keyLabel
        self.window = window; self.recheck = recheck
    }

    public func start() { approver.observe { [weak self] in self?.change($0) } }

    /// The approval a spoken answer would go to, or nil while nothing is waiting for one.
    public var waitingID: String? { if case .waiting(let id, _) = status { id } else { nil } }

    /// Applies what was heard to approval `id`. Returns a line to show when the answer did not settle it.
    /// An answer that is neither yes nor no is asked for once more in the same window, then the card stays pending for the other surfaces; it is never denied for being unclear.
    public func heard(_ text: String, for id: String) -> String? {
        guard waitingID == id else { return "That was already answered." }
        exchange?.heard = text
        let answer = SpokenAnswer(heard: text)
        if answer == .unclear {
            guard !reasked else { return "Still not clear, so it stays waiting. Check the screen." }
            reasked = true
            Task { _ = await speech.speak("Say confirm or no.") }
            return "Didn't understand. Hold \(keyLabel()) and say confirm or no."
        }
        if answer == .confirm, !mayApprove { return "I could not read all of it aloud. Check the screen." }
        switch approver.answer(id, answer == .confirm ? .allowOnce : .deny, by: .voice) {
        case .staleApproval: return "That was already answered."
        case .accepted: return nil
        }
    }

    /// The person gave up speaking, or the microphone failed. The approval stays open for the other surfaces.
    public func abandon(_ id: String) {
        guard current == id else { return }
        task?.cancel()
        current = nil
        status = .idle
        next()
    }

    /// The hold key went down while a read-back plays. The read-back stops so it is not heard as the person, and its approval stays open for the other surfaces.
    public func interruptReading() {
        if case .reading = status { speech.stop() }
    }

    private func change(_ change: Approver.Change) {
        switch change {
        case .requested(let pending):
            queue.append(pending)
            next()
        case .resolved(let id):
            queue.removeAll { $0.id == id }
            guard current == id else { return }
            task?.cancel()
            current = nil
            status = .idle
            speech.stop()
            next()
        }
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        guard canHear(), micFree() else {
            waiter?.cancel()
            waiter = Task { [weak self, recheck] in
                try? await Task.sleep(for: recheck)
                guard let self, !Task.isCancelled else { return }
                next()
            }
            return
        }
        let pending = queue.removeFirst()
        current = pending.id
        reasked = false
        status = .reading(pending.id)
        task = Task { await run(pending) }
    }

    private func run(_ pending: PendingApproval) async {
        let line = SpokenText.readBack(tool: pending.request.tool, action: pending.request.action, summary: pending.request.summary, key: keyLabel())
        exchange = (pending.request, line.text, nil)
        let said = await speech.speak(line.text)
        guard !Task.isCancelled, current == pending.id else { return }
        guard said else { current = nil; status = .idle; return next() }
        mayApprove = line.complete
        status = .waiting(pending.id, until: Date.now.addingTimeInterval(Double(window.components.seconds)))
        try? await Task.sleep(for: window)
        guard !Task.isCancelled, current == pending.id else { return }
        abandon(pending.id)
    }
}

/// Speaks a reply as it is written, when the message that caused it was spoken. A new message, the hold key, or turning voice off cuts it off.
/// Each piece goes straight to the speech output's queue, which makes the next while the last plays; one consumer waits for that queue to run dry.
@MainActor
public final class SpokenReplies {
    private let speech: any SpeechOutput
    private let enabled: () -> Bool
    private let progressEnabled: () -> Bool
    private let now: () -> ContinuousClock.Instant
    private let tick: Duration
    private var voiceRun: Int?
    private var stream = SpokenStream()
    private var progress = SpokenProgress()
    private var started = ContinuousClock.Instant.now
    private var tool = ""
    private var latest: (run: Int, text: String)?
    private var consumer: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    /// True from the moment something is queued until it was all said or cut off.
    public var isSpeaking: Bool { consumer != nil }
    /// A reply, not an announcement or a progress note, was queued since the last cut or spoken message.
    public private(set) var replied = false
    /// A task's question that waits for an answer was queued since the last cut or spoken message.
    public private(set) var asked = false
    /// Everything queued was said to its end.
    public var onIdle: (() -> Void)?

    /// `tick` is how often a held first sentence and a progress note are checked for.
    public init(speech: any SpeechOutput, enabled: @escaping () -> Bool, progress: @escaping () -> Bool = { false },
                now: @escaping () -> ContinuousClock.Instant = { .now }, tick: Duration = .milliseconds(250)) {
        self.speech = speech; self.enabled = enabled; progressEnabled = progress; self.now = now; self.tick = tick
    }

    /// A spoken message started run `run` or joined it while it ran; that run's reply is the one to say. Text already written is not read.
    public func sentByVoice(during run: Int) {
        guard voiceRun != run else { return }
        voiceRun = run
        stream = SpokenStream()
        progress = SpokenProgress()
        started = now()
        tool = ""
        consumeFollowUp()
        if let latest, latest.run == run { stream.skip(latest.text) }
        ticker?.cancel()
        ticker = Task { [weak self, tick] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard let self, !Task.isCancelled else { return }
                check()
            }
        }
    }

    /// Every event of run `run`, before the chat handles it.
    public func feed(run: Int, event: RickEvent) {
        switch event {
        case .textSnapshot(let text):
            latest = (run, text)
            if voiceRun == run { enqueue(stream.accept(snapshot: text, at: now())) }
        case .toolStarted(let name, _, _, _):
            guard voiceRun == run else { return }
            tool = name
            stream.toolStarted()
        case .toolFinished:
            if voiceRun == run { tool = "" }
        default: break
        }
    }

    /// The chat is idle on run `run` with `reply` as its newest answer. Says what is left of it if a spoken message belongs to that run; a run that did not end cleanly goes quiet.
    public func settled(run: Int, reply: String?) {
        guard voiceRun == run else { return }
        voiceRun = nil
        ticker?.cancel()
        guard let reply else { return cutOff() }
        enqueue(stream.settle(with: reply, at: now()))
    }

    /// Says a line that is not a reply, in turn with the replies, never over them. `asking` marks a question that waits for an answer.
    public func announce(_ line: String, asking: Bool = false) { enqueue([line], reply: false, asking: asking) }

    /// The microphone was opened for what `replied` and `asked` stand for, so the next spoken line does not open it again.
    public func consumeFollowUp() { (replied, asked) = (false, false) }

    /// Silences what is playing and queued, and the rest of the current run. Stops only speech of its own, never a read-back that began since.
    public func cutOff() {
        voiceRun = nil
        ticker?.cancel()
        consumeFollowUp()
        guard let consumer else { return }
        consumer.cancel()
        self.consumer = nil
        speech.stop()
    }

    private func check() {
        let at = now()
        enqueue(stream.release(at: at))
        guard progressEnabled(), !isSpeaking, let line = progress.note(label: tool, elapsed: at - started, spokenSoFar: stream.hasSpoken, now: at) else { return }
        enqueue([line], reply: false)
    }

    private func enqueue(_ lines: [String], reply: Bool = true, asking: Bool = false) {
        guard !lines.isEmpty, enabled() else { return }
        replied = replied || reply
        asked = asked || asking
        for line in lines { speech.enqueue(line) }
        if consumer == nil { consumer = Task { [weak self] in await self?.drain() } }
    }

    /// Waits until the output has said everything queued. A line queued while it was finishing keeps the wait going.
    private func drain() async {
        var said = true
        repeat { said = await speech.drained() } while said && speech.isSpeaking && !Task.isCancelled
        guard !Task.isCancelled else { return }
        consumer = nil
        if said { onIdle?() }
    }
}
