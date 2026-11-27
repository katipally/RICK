import Foundation
import Observation
import os
import RCore
import RHome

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
    /// Gets the audio ready for speech that is about to be queued, so the first words do not wait for it. Costs nothing if speech does not follow.
    func prewarm()
    /// True from the moment a line is queued until the last one was said or cut off.
    var isSpeaking: Bool { get }
    /// How loud Rick is right now, smoothed, from 0 to 1.
    var level: Float { get }
    /// How many words a second Rick says, so text can be shown as fast as it is heard.
    var wordsPerSecond: Double { get }
    /// Words queued since the output was made, and how many of them were heard: a line counts as heard once it was cut off, and the line playing counts by how much of it has played.
    /// Nil when the output cannot tell. Both only grow, so the difference between two readings is what was said in between.
    var wordsSpoken: (queued: Int, heard: Double)? { get }
    /// How many times the output was stopped, which counts the line cut off as heard in `wordsSpoken`. A line queued before a change was cut, however much of it `wordsSpoken` credits.
    var cuts: Int { get }
}

public extension SpeechOutput {
    var wordsPerSecond: Double { SpeechPace.typical }
    var wordsSpoken: (queued: Int, heard: Double)? { nil }
    var cuts: Int { 0 }
    func prewarm() {}
}

/// How the text of a reply is shown while the reply is spoken.
public struct ReplyVoice: Sendable {
    /// Words a second the voice speaks at, for text that has nothing of the voice to follow.
    public var rate: Double
    /// Where the voice is in the run's text, or nil when it cannot tell: it is saying the UTF-8 `range` of the run's snapshot and has said `heard` of it, from 0 to 1.
    /// Text before the range may show and text in it follows the voice word for word, so text the voice skips, such as a list, shows once the voice is past it.
    /// Once everything queued was heard, the range is empty and starts where the text that may still be said begins.
    public var at: (range: Range<Int>, heard: Double)?

    public init(rate: Double, at: (range: Range<Int>, heard: Double)? = nil) { self.rate = rate; self.at = at }
}

/// How fast Rick talks, learned from what was said so far and kept between replies so the next one starts from it.
public struct SpeechPace: Sendable {
    /// Average English speech, about 160 words a minute, until something has been said.
    public static let typical = 2.7
    private static let smoothing = 0.3

    public private(set) var wordsPerSecond = typical

    public init() {}

    /// Speech outside half to double `typical` is a measuring glitch, such as callbacks that arrive together, and is clamped.
    public mutating func observe(words: Int, over seconds: Double) {
        guard words > 0, seconds > 0 else { return }
        let sample = min(max(Double(words) / seconds, Self.typical / 2), Self.typical * 2)
        wordsPerSecond += (sample - wordsPerSecond) * Self.smoothing
    }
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
    private let isSpoken: (ApprovalRequest) -> Bool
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
    /// `isSpoken` says whether a request belongs to a voice conversation; one that does not is never read aloud and shows no voice line.
    /// Listening for a request stops `window` after its read-back; the request itself stays open for the other surfaces until they answer or it expires.
    public init(approver: Approver, speech: any SpeechOutput, canHear: @escaping () -> Bool, micFree: @escaping () -> Bool = { true }, isSpoken: @escaping (ApprovalRequest) -> Bool = { _ in true }, keyLabel: @escaping () -> String,
                window: Duration = .seconds(25), recheck: Duration = .milliseconds(250)) {
        self.approver = approver; self.speech = speech; self.canHear = canHear; self.micFree = micFree; self.isSpoken = isSpoken; self.keyLabel = keyLabel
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
            guard isSpoken(pending.request) else { return }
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
        let said = if SpokenLanguage.isForeign(line.text) { false } else { await speech.speak(line.text) }
        guard !Task.isCancelled, current == pending.id else { return }
        guard said else { current = nil; status = .idle; return next() }
        mayApprove = line.complete
        status = .waiting(pending.id, until: Date.now.addingTimeInterval(Double(window.components.seconds)))
        try? await Task.sleep(for: window)
        guard !Task.isCancelled, current == pending.id else { return }
        abandon(pending.id)
    }
}

/// Speaks a reply as it is written, when the message that caused it was spoken. A new message, the hold key, or turning voice off cuts it off, and so does a reply that turns out not to be English, which stays on screen.
/// Each piece goes straight to the speech output's queue, which makes the next while the last plays; one consumer waits for that queue to run dry.
@MainActor
public final class SpokenReplies {
    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "perf")

    private let speech: any SpeechOutput
    private let enabled: () -> Bool
    private let progressEnabled: () -> Bool
    private let turn: () -> String?
    private let now: () -> ContinuousClock.Instant
    private let tick: Duration
    private let cuePoll: Duration
    private var voiceRun: Int?
    private var stream = SpokenStream()
    /// UTF-8 bytes of the run's text at which its language is judged next, growing by half each time so a long reply is judged O(log length) times.
    private var nextLanguageCheck = SpokenLanguage.minLetters
    private var progress = SpokenProgress()
    private var started = ContinuousClock.Instant.now
    private var tool = ""
    private var latest: (run: Int, text: String)?
    /// The pieces of the run's text queued to be said: the snapshot range each was said from, where its words start among the words the output was given, how many it has, and the output's `cuts` when it was queued.
    private var said: [(source: Range<Int>, from: Int, words: Int, cuts: Int)] = []
    /// Pieces of `stream.sources` already queued or dropped.
    private var placed = 0
    /// When the reply's first text arrived, until its first sentence was queued to be said.
    private var firstToken: (at: ContinuousClock.Instant, interval: OSSignpostIntervalState)?
    private var consumer: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    /// Cues of the spoken run whose sentence has not started playing, in reply order.
    private var pendingCues: [ReplyCue] = []
    private var cueWatcher: Task<Void, Never>?

    /// Runs a cue of a reply: at once for text, and for a spoken run as the audio of the sentence the cue follows begins.
    public var onCue: (@MainActor (ReplyCue) -> Void)?

    /// True from the moment something is queued until it was all said or cut off.
    public var isSpeaking: Bool { consumer != nil }
    /// `isSpeaking`, or a spoken run is going whose reply may still be said.
    public var isUnderWay: Bool { voiceRun != nil || consumer != nil }
    /// A reply, not an announcement or a progress note, was queued since the last cut or spoken message.
    public private(set) var replied = false
    /// A task's question that waits for an answer was queued since the last cut or spoken message.
    public private(set) var asked = false
    /// Everything queued was said to its end.
    public var onIdle: (() -> Void)?

    /// How to show the reply while its run is spoken or what was queued of it is still being said. Nil when nothing is spoken, so the text keeps its own pace.
    public var voice: ReplyVoice? {
        guard enabled(), voiceRun != nil || consumer != nil && replied else { return nil }
        return ReplyVoice(rate: speech.wordsPerSecond, at: position)
    }

    /// The first piece not heard in full and how much of it was. O(pieces).
    private var position: (range: Range<Int>, heard: Double)? {
        guard let heard = speech.wordsSpoken?.heard else { return nil }
        guard let piece = said.first(where: { Double($0.from + $0.words) > heard }) else { return (stream.decided..<stream.decided, 0) }
        return (piece.source, max(0, heard - Double(piece.from)) / Double(max(1, piece.words)))
    }

    /// `tick` is how often a progress note is checked for, and `cuePoll` how often a waiting cue is checked against the audio. `turn` names the task the run being spoken belongs to, for the log lines a latency report joins.
    public init(speech: any SpeechOutput, enabled: @escaping () -> Bool, progress: @escaping () -> Bool = { false }, turn: @escaping () -> String? = { nil },
                now: @escaping () -> ContinuousClock.Instant = { .now }, tick: Duration = .milliseconds(100), cuePoll: Duration = .milliseconds(40)) {
        self.speech = speech; self.enabled = enabled; progressEnabled = progress; self.turn = turn; self.now = now; self.tick = tick; self.cuePoll = cuePoll
    }

    /// A spoken message started run `run` or joined it while it ran; that run's reply is the one to say. Text already written is not read.
    public func sentByVoice(during run: Int) {
        guard voiceRun != run else { return }
        endFirstSentenceTiming(queued: false)
        dropCues("a new spoken run began")
        voiceRun = run
        stream = SpokenStream()
        nextLanguageCheck = SpokenLanguage.minLetters
        (said, placed) = ([], 0)
        progress = SpokenProgress()
        started = now()
        tool = ""
        consumeFollowUp()
        if let latest, latest.run == run { stream.skip(latest.text) }
        if enabled() { speech.prewarm() }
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
            let before = latest?.run == run ? latest?.text ?? "" : ""
            latest = (run, text)
            guard voiceRun == run else { return }
            if text.utf8.count >= nextLanguageCheck {
                nextLanguageCheck = text.utf8.count * 3 / 2
                if SpokenLanguage.isForeign(text) { flushCues("the reply is not English"); return cutOff() }
            }
            if firstToken == nil, !stream.hasSpoken, !text.isEmpty {
                firstToken = (now(), Self.signposter.beginInterval("firstSentence"))
                if enabled() { speech.prewarm() }
            }
            let rewrites = stream.rewrites
            let pieces = stream.accept(snapshot: text)
            // The text was rewritten, as when a round retries, so the places the waiting cues point at past what still matches are gone. A tag that takes the space before it
            // shortens the text by that space only, which leaves every earlier cue where it was.
            if stream.rewrites != rewrites { dropCues("the text was rewritten", after: zip(before.utf8, text.utf8).prefix { $0 == $1 }.count) }
            enqueue(pieces)
        case .toolStarted(let name, _, _, _):
            guard voiceRun == run else { return }
            tool = name
            stream.toolStarted()
        case .toolFinished:
            if voiceRun == run { tool = "" }
        case .cue(let cue):
            guard voiceRun == run, enabled(), speech.wordsSpoken != nil else { log("fired at once, nothing to time it by", cue); onCue?(cue); return }
            log("queued", cue)
            pendingCues.append(cue)
            fireDueCues()
            watchCues()
        default: break
        }
    }

    /// The chat is idle on run `run` with `reply` as its newest answer. Says what is left of it if a spoken message belongs to that run; a run that did not end cleanly goes quiet.
    public func settled(run: Int, reply: String?) {
        guard voiceRun == run else { return }
        voiceRun = nil
        ticker?.cancel()
        guard let reply else { return cutOff() }
        guard !SpokenLanguage.isForeign(reply) else { flushCues("the reply is not English"); return cutOff() }
        enqueue(stream.settle(with: reply))
        endFirstSentenceTiming(queued: false)
        if consumer == nil { flushCues("the run ended with nothing playing") }
    }

    /// Says a line that is not a reply, in turn with the replies, never over them. `asking` marks a question that waits for an answer.
    public func announce(_ line: String, asking: Bool = false) {
        guard !SpokenLanguage.isForeign(line) else { return }
        enqueue([line], reply: false, asking: asking)
    }

    /// The sentence of the newest text that ends at UTF-8 offset `end`, at most 200 characters: what a cue that sits there points at. Nil when there is none. O(length of the text).
    public func sentence(endingAt end: Int) -> String? {
        guard let text = latest?.text, end > 0 else { return nil }
        let head = Array(text.utf8.prefix(end))
        let start = head.indices.dropLast().last { [UInt8(ascii: "."), UInt8(ascii: "!"), UInt8(ascii: "?"), UInt8(ascii: "\n")].contains(head[$0]) }.map { $0 + 1 } ?? 0
        let line = String(decoding: head[start...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.suffix(200))
    }

    /// The microphone was opened for what `replied` and `asked` stand for, so the next spoken line does not open it again.
    public func consumeFollowUp() { (replied, asked) = (false, false) }

    /// Silences what is playing and queued, and the rest of the current run. Stops only speech of its own, never a read-back that began since.
    public func cutOff() {
        voiceRun = nil
        ticker?.cancel()
        dropCues("speech was cut off")
        endFirstSentenceTiming(queued: false)
        consumeFollowUp()
        guard let consumer else { return }
        consumer.cancel()
        self.consumer = nil
        speech.stop()
    }

    /// Fires the cues whose sentence has begun to play, in order. A cue waits for the first said piece that reaches its place in the text, which is the next piece when the text there is not said,
    /// such as a list. A cue whose piece was queued before the output was last stopped is dropped, since stopping counts the cut sentences as heard. O(cues x pieces) per call, and a call is made every `cuePoll` only while a cue waits.
    private func fireDueCues() {
        guard let heard = speech.wordsSpoken?.heard else { return flushCues("the output cannot tell what was heard") }
        while let cue = pendingCues.first, let piece = said.first(where: { $0.source.upperBound >= cue.at }) {
            if piece.cuts == speech.cuts {
                guard heard > Double(piece.from) else { return }
                log("fired, its sentence began playing", cue)
                onCue?(cue)
            } else {
                log("dropped, the output was stopped after its sentence was queued (cuts \(piece.cuts) then, \(speech.cuts) now)", cue)
            }
            pendingCues.removeFirst()
        }
    }

    private func watchCues() {
        guard cueWatcher == nil, !pendingCues.isEmpty else { return }
        cueWatcher = Task { [weak self, cuePoll] in
            while !Task.isCancelled {
                try? await Task.sleep(for: cuePoll)
                guard let self, !Task.isCancelled else { return }
                fireDueCues()
                if pendingCues.isEmpty { cueWatcher = nil; return }
            }
        }
    }

    /// Fires every waiting cue now: the run ended or the audio drained, so no later sentence will start for them.
    private func flushCues(_ reason: String) {
        let waiting = pendingCues
        pendingCues = []
        cueWatcher?.cancel()
        cueWatcher = nil
        for cue in waiting { log("fired early, \(reason)", cue); onCue?(cue) }
    }

    /// Drops the waiting cues, except those at or before byte `keep` of the run's text.
    private func dropCues(_ reason: String, after keep: Int = -1) {
        for cue in pendingCues where cue.at > keep { log("dropped, \(reason)", cue) }
        pendingCues.removeAll { $0.at > keep }
        if pendingCues.isEmpty { cueWatcher?.cancel(); cueWatcher = nil }
    }

    /// One line per step of a cue's life, timed from the start of the run, so the wait between a cue and its sentence can be measured.
    private func log(_ what: String, _ cue: ReplyCue) {
        RickLog.info("Cue \(cue.action.rawValue) at byte \(cue.at) \(what), \(Int((now() - started) / .milliseconds(1))) ms into the run, \(pendingCues.count) waiting\(TurnTag(turn: turn()).suffix)")
    }

    private func check() {
        let at = now()
        guard progressEnabled(), !isSpeaking, let line = progress.note(label: tool, elapsed: at - started, spokenSoFar: stream.hasSpoken, now: at) else { return }
        enqueue([line], reply: false)
    }

    private func enqueue(_ lines: [String], reply: Bool = true, asking: Bool = false) {
        let sources = reply ? Array(stream.sources[min(placed, stream.sources.count)...]) : []
        if reply { placed = stream.sources.count }
        guard !lines.isEmpty, enabled() else { return }
        replied = replied || reply
        asked = asked || asking
        if reply { endFirstSentenceTiming(queued: true) }
        TurnTag.$current.withValue(TurnTag(turn: turn())) {
            for (index, line) in lines.enumerated() {
                let from = speech.wordsSpoken?.queued
                speech.enqueue(line)
                guard let from, let to = speech.wordsSpoken?.queued, index < sources.count, let source = sources[index] else { continue }
                said.append((source, from, to - from, speech.cuts))
            }
        }
        if consumer == nil { consumer = Task { [weak self] in await self?.drain() } }
    }

    /// The speech output logs the rest of the way to the first sound, so the two lines add up to the time from the first token to first audio.
    private func endFirstSentenceTiming(queued: Bool) {
        guard let firstToken else { return }
        self.firstToken = nil
        Self.signposter.endInterval("firstSentence", firstToken.interval)
        // The tag holds only a task id; `evals/latency.py` joins the line to its model round by it.
        if queued { RickLog.info("Spoken reply: first sentence queued \(Int((now() - firstToken.at) / .milliseconds(1))) ms after the first token\(TurnTag(turn: turn()).suffix, privacy: .public)") }
    }

    /// Waits until the output has said everything queued. A line queued while it was finishing keeps the wait going.
    private func drain() async {
        var said = true
        repeat { said = await speech.drained() } while said && speech.isSpeaking && !Task.isCancelled
        guard !Task.isCancelled else { return }
        consumer = nil
        // Not said means stopped from outside or never made, so the sentences the waiting cues belong to were not heard.
        if said { if voiceRun == nil { flushCues("the audio drained") }; onIdle?() } else { dropCues("the audio was cut off or never made") }
    }
}
