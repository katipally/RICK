import AVFoundation
import Foundation
import Observation
import RCore
import RHome
import RPhone

/// A spoken conversation with Rick: the person talks, a pause ends the request, it goes through the open thread like a typed message, and the reply is spoken sentence by sentence as it streams.
/// The microphone stays open while Rick speaks so the person can cut in: new words stop the voice (and the reply, if it is still being written) and start the next request.
/// Everything runs on this iPhone's speech recognition and voice; the words leave it only the way a typed message does.
/// It outlives the voice screen: with the `audio` background mode it keeps going with the screen off, shown by Rick's Live Activity, until it is ended from there, goes quiet, or the system takes the audio.
@MainActor @Observable
final class VoiceSession {
    enum Phase: Equatable {
        /// `nil` until the speech model reports a download.
        case preparing(Double?)
        case listening, thinking, speaking
        /// A call, another app's audio or the loss of the headphones took the audio; resumes by itself when the system says it may.
        case paused
        case stopped(String, needsSettings: Bool)
    }

    private(set) var phase = Phase.preparing(nil) {
        didSet {
            lastActivity = .now
            publish()
        }
    }
    /// What the person said, live while they talk and as sent afterwards.
    private(set) var transcript = ""
    /// Rick's reply as written so far.
    private(set) var reply = "" { didSet { if reply != oldValue { publish() } } }
    /// Why the last request got no spoken answer.
    private(set) var problem: String?
    private(set) var isMuted = false { didSet { publish() } }
    /// Counted when listening starts and when a request is sent, for the haptics.
    private(set) var listenCues = 0
    private(set) var sendCues = 0
    let speech = SpeechSynth()

    /// How loud the microphone or Rick is, for the orb. Read every frame, so it is not observed.
    var level: Float {
        switch phase {
        case .listening: isMuted ? 0 : listener?.meter.value ?? 0
        case .speaking: speech.level
        default: 0
        }
    }

    var isLive: Bool {
        switch phase {
        case .preparing, .listening, .thinking, .speaking: true
        case .paused, .stopped: false
        }
    }

    /// What the thread shows of the turn this session started: the reply row that did not exist before it, and the thread's status.
    private struct Snapshot: Equatable, Sendable {
        var replyID: String?
        var text: String
        var status: ThreadStatus

        @MainActor init(_ thread: ThreadModel, excluding earlier: Set<String>) {
            let row = thread.rows.last { $0.kind == .rick && !earlier.contains($0.id) }
            (replyID, text, status) = (row?.id, row?.text ?? "", thread.status)
        }
    }

    /// The one conversation, which the voice screen shows and the Live Activity's buttons act on.
    private(set) static var live: VoiceSession?

    @ObservationIgnored private let thread: ThreadModel
    @ObservationIgnored private let dictionary: () -> [String]
    @ObservationIgnored private var listener: SpeechListener?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var audioEvents: Task<Void, Never>?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored private var idle: Task<Void, Never>?
    @ObservationIgnored private var endpoint = UtteranceEndpoint()
    @ObservationIgnored private var began = false
    @ObservationIgnored private var turnActive = false
    @ObservationIgnored private var turnBegun = false
    @ObservationIgnored private var lastActivity = ContinuousClock.now
    @ObservationIgnored private var startedAt = Date.now
    @ObservationIgnored private var closing: Task<Void, Never>?
    /// The audio session activation that `start` is waiting on, which no longer matters once `epoch` has moved on.
    @ObservationIgnored private var activation: Task<Void, Never>?
    @ObservationIgnored private var epoch = 0

    /// How long a conversation may stay quiet with the microphone open before it ends. Not measured.
    private static let idleLimit = Duration.seconds(120)
    /// How long a sent message may go without the turn showing any sign of running. Not measured.
    private static let startLimit = Duration.seconds(15)
    /// How long a barge-in waits for the stopped reply to finish before the next request is sent.
    private static let settleLimit = Duration.seconds(5)

    /// `dictionary` is the person's own spellings, applied to what was heard.
    init(thread: ThreadModel, dictionary: @escaping () -> [String]) {
        self.thread = thread
        self.dictionary = dictionary
    }

    // MARK: lifecycle

    /// The running conversation, or a new one on the person's own spellings.
    static func current(app: AppModel) -> VoiceSession {
        if let live { return live }
        let made = VoiceSession(thread: app.thread, dictionary: { [settings = app.settings] in settings.voiceDictionary })
        live = made
        return made
    }

    static var canListen: Bool { AVAudioApplication.shared.recordPermission == .granted }

    /// What the Start intent does, in the app process the system starts for a button or Siri. The activity is started here too, since only inside the intent may it start with the app in the background.
    static func startFromIntent(showing: Bool) async {
        let app = AppModel.shared
        await app.bootstrap()
        let session = current(app: app)
        session.start()
        await session.activation?.value
        await TaskActivityCenter.settle()
        if showing { app.open(.voice) }
    }

    func start() {
        guard !began else { return }
        ReadAloud.shared.stop()
        ReplySpeaker.shared.stop()
        phase = .preparing(nil)
        problem = nil
        began = true
        startedAt = .now
        let generation = epoch
        activation = Task { [weak self] in
            guard self?.epoch == generation else { return }
            do { try await VoiceAudio.beginConversation() } catch {
                guard let self, epoch == generation else { return }
                return halt(.stopped(error.localizedDescription, needsSettings: false))
            }
            guard let self, epoch == generation else { return }
            audioEvents = Task { [weak self] in
                for await event in VoiceAudio.events() {
                    guard let self else { return }
                    audio(event)
                }
            }
            watchIdle()
            listen()
            publish()
        }
    }

    /// Lets go of the microphone and the audio session, and takes the conversation off the lock screen. A reply still being written carries on into the thread.
    func end() {
        teardown()
        if Self.live === self { Self.live = nil }
        TaskActivityCenter.voice(nil)
    }

    /// `end`, returning once the microphone is closed and the audio session released, for an intent that must not return before.
    func endAndWait() async {
        end()
        await closing?.value
        await TaskActivityCenter.flush()
    }

    /// Mute or unmute to `muted`, whatever it is now, so a button pressed twice in a row does not undo itself.
    func setMuted(_ muted: Bool) {
        if isMuted != muted { toggleMute() }
    }

    private func teardown() {
        guard began else { return }
        began = false
        epoch += 1
        for task in [events, audioEvents, watcher, turn, idle] { task?.cancel() }
        (events, audioEvents, watcher, turn, idle) = (nil, nil, nil, nil, nil)
        speech.stop()
        let old = listener
        listener = nil
        closing = Task {
            await old?.stop()
            VoiceAudio.endConversation()
        }
    }

    private var presence: RickTaskAttributes.VoicePhase? {
        switch phase {
        case .preparing, .listening: isMuted ? .muted : .listening
        case .thinking: .thinking
        case .speaking: .speaking
        case .paused: .paused
        case .stopped: nil
        }
    }

    private func publish() {
        guard began, let presence else { return TaskActivityCenter.voice(nil) }
        TaskActivityCenter.voice(.init(phase: presence, muted: isMuted, startedAt: startedAt, tail: reply))
    }

    /// Starts again after a pause or a failure.
    func retry() {
        guard began else { return start() }
        phase = .preparing(nil)
        problem = nil
        let generation = epoch
        Task { [weak self] in
            do { try await VoiceAudio.reactivate() } catch {
                guard let self, epoch == generation else { return }
                return halt(.stopped(error.localizedDescription, needsSettings: false))
            }
            guard let self, epoch == generation else { return }
            if !isMuted { listen() } else { phase = .listening }
        }
    }

    /// A muted microphone is closed, not only ignored. Rick can still be heard replying.
    func toggleMute() {
        guard isLive else { return }
        isMuted.toggle()
        if isMuted {
            closeListener()
            watcher?.cancel()
            watcher = nil
            endpoint.reset()
            transcript = ""
            if case .preparing = phase { phase = .listening }
        } else {
            listen()
        }
    }

    // MARK: listening

    private func listen() {
        guard listener == nil else { return }
        let listener = SpeechListener()
        self.listener = listener
        events = Task { [weak self] in
            for await event in listener.start(locale: .current) {
                guard let self, self.listener === listener else { return }
                apply(event)
            }
            guard let self, self.listener === listener, began else { return }
            halt(.stopped(String(localized: "Voice stopped unexpectedly."), needsSettings: false))
        }
    }

    private func closeListener() {
        let old = listener
        listener = nil
        Task { await old?.stop() }
    }

    private func apply(_ event: SpeechListener.Event) {
        switch event {
        case .preparing(let fraction): if case .preparing = phase { phase = .preparing(fraction) }
        case .ready: if case .preparing = phase { phase = .listening; listenCues += 1 }
        case .text(let words): heard(words)
        case .configurationChanged:
            closeListener()
            if !isMuted { listen() }
        case .failed(let message, let needsSettings): halt(.stopped(message, needsSettings: needsSettings))
        }
    }

    private func heard(_ raw: String) {
        lastActivity = .now
        let text = DictionaryCorrector.correct(raw, using: dictionary())
        switch phase {
        case .listening:
            if !reply.isEmpty { (reply, problem) = ("", nil) }
            transcript = text
            endpoint.hear(text)
            if endpoint.hasWords { watchEndpoint() }
        case .speaking:
            // Rick's own voice that got past the echo cancellation is not the person.
            if speech.isEcho(text) { _ = listener?.commit(); return }
            if text.split(whereSeparator: \.isWhitespace).count >= 2 || SpokenStop.matches(text) { bargeIn(with: text) }
        default: break
        }
    }

    /// The person spoke over Rick: the voice stops, and so does the reply if it is still being written, and what they said becomes the next request.
    private func bargeIn(with text: String) {
        speech.stop()
        turn?.cancel()
        turn = nil
        if turnActive { thread.stop() }
        phase = .listening
        listenCues += 1
        transcript = text
        reply = ""
        endpoint.reset()
        endpoint.hear(text)
        watchEndpoint()
    }

    /// Looks every 100 ms while words are waiting to be taken for a finished request, and not at all otherwise.
    private func watchEndpoint() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                endpoint.hear(level: listener?.meter.value ?? 0)
                if endpoint.isComplete() {
                    watcher = nil
                    return send()
                }
            }
        }
    }

    // MARK: asking

    private func send() {
        guard phase == .listening, let listener else { return }
        let text = DictionaryCorrector.correct(listener.commit(), using: dictionary()).trimmingCharacters(in: .whitespacesAndNewlines)
        endpoint.reset()
        guard !text.isEmpty else { return }
        transcript = text
        sendCues += 1
        if SpokenStop.matches(text) {
            if turnActive { thread.stop() }
            return
        }
        turn = Task { [weak self] in await self?.ask(text) }
    }

    private func ask(_ text: String) async {
        phase = .thinking
        problem = nil
        await settleTurn()
        guard !Task.isCancelled else { return }
        let earlier = Set(thread.rows.lazy.filter { $0.kind == .rick }.map(\.id))
        await thread.send(text, media: [])
        guard !Task.isCancelled else { return }
        if case .failed(let why)? = thread.rows.last(where: { $0.kind == .user })?.delivery {
            problem = why
            return listenAgain()
        }
        await follow(excluding: earlier)
        guard !Task.isCancelled else { return }
        listenAgain()
    }

    /// A reply stopped by a barge-in is still storing itself; a new message sent now would be refused as busy.
    private func settleTurn() async {
        let limit = ContinuousClock.now + Self.settleLimit
        while thread.status.isRunning, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// Speaks the reply as the thread writes it, and returns once the turn is over and everything queued was said or cut off.
    private func follow(excluding earlier: Set<String>) async {
        var stream = SpokenStream()
        var latest = ""
        var status = ThreadStatus.idle
        var inStep = false
        turnBegun = false
        turnActive = true
        defer { turnActive = false }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.startLimit)
            guard let self, !Task.isCancelled, !turnBegun else { return }
            turn?.cancel()
            problem = String(localized: "Rick did not start answering.")
            listenAgain()
        }
        defer { watchdog.cancel() }

        for await snapshot in Observations({ [thread] in Snapshot(thread, excluding: earlier) }) {
            guard !Task.isCancelled else { return }
            turnBegun = turnBegun || snapshot.status.isRunning || snapshot.replyID != nil
            guard turnBegun else { continue }
            status = snapshot.status
            let step: Bool
            if case .step = status { step = true } else { step = false }
            if step, !inStep { stream.toolStarted() }
            inStep = step
            if snapshot.text != latest {
                latest = snapshot.text
                reply = latest
                say(stream.accept(snapshot: latest))
            }
            if !status.isRunning { break }
        }
        guard !Task.isCancelled else { return }
        turnActive = false
        say(stream.settle(with: latest))
        if case .failed(let why) = status { problem = why }
        else if latest.isEmpty, let reason = thread.notReady?.reason { problem = reason }
        if speech.isSpeaking { _ = await speech.drained() }
    }

    private func say(_ pieces: [String]) {
        for piece in pieces { speech.enqueue(piece) }
        guard !pieces.isEmpty, phase == .thinking else { return }
        // What the microphone heard while Rick was working was noise or the person thinking aloud, not a request.
        _ = listener?.commit()
        endpoint.reset()
        phase = .speaking
    }

    private func listenAgain() {
        guard began, isLive else { return }
        _ = listener?.commit()
        endpoint.reset()
        phase = .listening
        listenCues += 1
    }

    // MARK: audio session

    private func audio(_ event: VoiceAudio.Event) {
        switch event {
        case .interrupted, .outputLost, .servicesReset: if isLive { halt(.paused) }
        case .interruptionEnded(let shouldResume): if phase == .paused, shouldResume { retry() }
        }
    }

    /// Stops listening and speaking and shows `next`. A turn already running in the thread carries on. A stop also lets go of the audio session, so a conversation nobody is looking at never keeps the microphone.
    private func halt(_ next: Phase) {
        for task in [events, watcher, turn] { task?.cancel() }
        (events, watcher, turn) = (nil, nil, nil)
        speech.stop()
        if case .stopped = next { teardown() } else { closeListener() }
        endpoint.reset()
        phase = next
    }

    /// Ends the conversation after a long quiet, so an open microphone is never forgotten. Sleeps until the next deadline instead of polling.
    private func watchIdle() {
        idle = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(until: lastActivity + Self.idleLimit)
                guard !Task.isCancelled else { return }
                guard ContinuousClock.now >= lastActivity + Self.idleLimit else { continue }
                if (phase == .listening && !isMuted) || phase == .paused { return halt(.stopped(String(localized: "Ended after a quiet while."), needsSettings: false)) }
                lastActivity = .now
            }
        }
    }
}
