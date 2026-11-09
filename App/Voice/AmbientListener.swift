import AppKit
import AVFoundation
import Observation
import RHome
import Speech
import os

/// Keeps the microphone open between requests so Rick can be called by name ("Hey Rick") and spoken over. Each is its own opt-in, and with both off the microphone is never opened here.
/// Everything stays on this Mac. Speech bands feed a `VoiceActivity`; only once someone speaks does a short transcription of the last two seconds run, and only to look for the wake phrase.
/// While Rick speaks the microphone is only used for speaking over it, and it is released whenever voice is off, a capture is running, the Mac sleeps or the screen is locked.
@MainActor @Observable
final class AmbientListener {
    enum Status: Equatable {
        case off
        case listening
        case paused(String)
        case unavailable(String)
    }

    private enum Mode { case wake, bargeIn }

    /// Voice must last this long before the wake phrase is looked for, and be gone this long before it counts as over.
    static let wakeOnset = 0.12
    static let wakeQuiet = 0.6
    /// Without the phrase this long into speech, the transcription stops and waits for the next pause.
    static let matchWindow = 4.0
    /// After the phrase, the rest of the request is awaited until a pause, but never longer than this.
    static let maxDeferral = 8.0
    static let cooldown = 1.5
    /// Speaking over Rick must last this long to cut it off, and for `duckOnset` of it the voice already drops.
    static let bargeOnset = 0.25
    static let duckOnset = 0.08
    static let duckRelease = 0.5
    /// The loudest band of `BandAnalyzer`, 0...1, above which a frame sounds like a voice.
    static let voiceLevel: Float = 0.15

    private(set) var status = Status.off
    /// Times the phrase was heard today, and speech that woke the transcriber without it. Both start again each day and when Rick quits.
    private(set) var wakes = 0
    private(set) var falseTriggers = 0
    var wokeToday: Int { Calendar.current.isDate(tallyDay, inSameDayAs: now()) ? wakes : 0 }

    /// What followed "Hey Rick", which starts the request.
    @ObservationIgnored var onWake: ((String) -> Void)?
    @ObservationIgnored var onBargeIn: (() -> Void)?

    @ObservationIgnored private let makeSource: () -> any AmbientAudio
    @ObservationIgnored private let settings: () -> HandsFreeSettings
    @ObservationIgnored private let problem: () -> String?
    @ObservationIgnored private let voiceIdle: () -> Bool
    @ObservationIgnored private let speaking: () -> Bool
    @ObservationIgnored private let speakerLevel: () -> Float
    @ObservationIgnored private let speakerMeasured: () -> Bool
    @ObservationIgnored private let echoMode: () -> EchoMode?
    @ObservationIgnored private let duck: (Bool) -> Void
    @ObservationIgnored private let away: () -> String?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let retry: Duration
    @ObservationIgnored private let poll: Duration
    @ObservationIgnored private var source: (any AmbientAudio)?
    @ObservationIgnored private var mode: Mode?
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var retryAt: ContinuousClock.Instant?
    /// The switches and the voice problem the last `apply` saw, so a settings write that changes none of them keeps the retry delay.
    @ObservationIgnored private var applied = (wakeWord: false, bargeIn: false, usable: false)
    @ObservationIgnored private var failure = ""
    @ObservationIgnored private var tallyDay: Date
    @ObservationIgnored private var activity = AmbientListener.wakeActivity
    @ObservationIgnored private var ducker = AmbientListener.duckActivity
    @ObservationIgnored private var barge = AmbientListener.bargeActivity
    @ObservationIgnored private var echo = EchoGate()
    @ObservationIgnored private var transcribing = false
    @ObservationIgnored private var ducked = false
    @ObservationIgnored private var heardAt = 0.0
    @ObservationIgnored private var matchedAt: Double?
    @ObservationIgnored private var remainder = ""
    @ObservationIgnored private var lastFrame = 0.0
    /// Frame time before which speech does not set off another wake or barge-in, so the words that just did are not heard twice while the capture opens.
    @ObservationIgnored private var cooldownUntil = 0.0

    private static var wakeActivity: VoiceActivity { VoiceActivity(onset: wakeOnset, quiet: wakeQuiet) }
    private static var duckActivity: VoiceActivity { VoiceActivity(onset: duckOnset, quiet: duckRelease) }
    private static var bargeActivity: VoiceActivity { VoiceActivity(onset: bargeOnset, quiet: 0) }

    /// `problem` is why listening cannot work right now, or nil. `away` is why this Mac is not in use, or nil. Both are read often, so they must be cheap.
    init(makeSource: @escaping () -> any AmbientAudio, settings: @escaping () -> HandsFreeSettings, problem: @escaping () -> String?,
         voiceIdle: @escaping () -> Bool, speaking: @escaping () -> Bool, speakerLevel: @escaping () -> Float, duck: @escaping (Bool) -> Void,
         speakerMeasured: @escaping () -> Bool = { true }, echoMode: @escaping () -> EchoMode? = { nil }, away: @escaping () -> String? = { nil }, now: @escaping () -> Date = { .now }, retry: Duration = .seconds(30), poll: Duration = .milliseconds(500)) {
        self.makeSource = makeSource; self.settings = settings; self.problem = problem; self.voiceIdle = voiceIdle; self.speaking = speaking
        self.speakerLevel = speakerLevel; self.speakerMeasured = speakerMeasured; self.echoMode = echoMode; self.duck = duck; self.away = away; self.now = now; self.retry = retry; self.poll = poll
        tallyDay = Calendar.current.startOfDay(for: now())
    }

    /// How speaking over Rick is told from Rick's own voice, once the microphone has opened at least once.
    var bargeInMode: EchoMode? { echoMode() }

    /// Why the microphone and on-device dictation cannot be used, or nil. Never asks for permission.
    static var microphoneProblem: String? {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined: return String(localized: "Rick needs microphone access first.")
        case .restricted: return String(localized: "Microphone access is restricted on this Mac.")
        default: return String(localized: "Microphone access is off for Rick.")
        }
        return SpeechTranscriber.isAvailable ? nil : String(localized: "On-device dictation is not available on this Mac.")
    }

    /// Applies the settings now, and keeps checking while either feature is on, so a change in what is playing, who is talking, or whether the Mac is in use takes effect within `poll`.
    func apply() {
        let current = settings()
        let wanted = (wakeWord: current.wakeWord, bargeIn: current.bargeIn, usable: problem() == nil)
        if wanted != applied { retryAt = nil; applied = wanted }
        if current.wakeWord || current.bargeIn {
            if ticker == nil {
                ticker = Task { [weak self, poll] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: poll)
                        guard let self, !Task.isCancelled else { return }
                        reconcile()
                    }
                }
            }
        } else {
            ticker?.cancel()
            ticker = nil
        }
        reconcile()
    }

    /// Opens, switches or releases the microphone to match what is wanted and allowed right now.
    func reconcile() {
        let current = settings()
        guard current.wakeWord || current.bargeIn else { return hold(.off) }
        if let problem = problem() { return hold(.unavailable(problem)) }
        if let retryAt, ContinuousClock.now < retryAt { return hold(.unavailable(failure)) }
        if let reason = away() { return hold(.paused(reason)) }
        if !voiceIdle() { return hold(.paused(String(localized: "Paused while you talk."))) }
        let next: Mode
        if speaking() {
            guard current.bargeIn else { return hold(.paused(String(localized: "Paused while Rick speaks."))) }
            next = .bargeIn
        } else {
            guard current.wakeWord else { return hold(.paused(String(localized: "Listens while Rick speaks."))) }
            next = .wake
        }
        if source == nil { open(next) } else if mode != next { switchMode(to: next) }
        setStatus(.listening)
    }

    private func hold(_ next: Status) {
        release()
        setStatus(next)
    }

    private func setStatus(_ next: Status) { if status != next { status = next } }

    private func open(_ next: Mode) {
        let fresh = makeSource()
        source = fresh
        resetDetectors()
        (lastFrame, cooldownUntil) = (0, 0)
        mode = next
        let events = fresh.start()
        consumer = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                handle(event)
            }
        }
    }

    private func switchMode(to next: Mode) {
        resetDetectors()
        mode = next
    }

    private func release() {
        consumer?.cancel()
        consumer = nil
        mode = nil
        resetDetectors()
        guard let old = source else { return }
        source = nil
        Task.detached { old.stop() }
    }

    private func resetDetectors() {
        endTranscription()
        (activity, ducker, barge) = (Self.wakeActivity, Self.duckActivity, Self.bargeActivity)
        echo.reset()
        if ducked { ducked = false; duck(false) }
    }

    private func handle(_ event: AmbientEvent) {
        switch event {
        case .frame(let bands, let loudness, let time):
            lastFrame = time
            let voiceLike = bands.max() > Self.voiceLevel
            switch mode {
            case .wake: listenForWake(voiceLike: voiceLike, at: time)
            case .bargeIn: listenForBargeIn(voiceLike: voiceLike, loudness: loudness, at: time)
            case nil: break
            }
        case .heard(let text):
            guard transcribing, let rest = WakePhrase.match(in: text) else { return }
            matchedAt = matchedAt ?? lastFrame
            remainder = rest
        case .failed(let message):
            RickLog.error("Listening for the wake word stopped: \(message)")
            failure = message
            retryAt = ContinuousClock.now + retry
            reconcile()
        }
    }

    private func listenForWake(voiceLike: Bool, at time: Double) {
        let event = activity.feed(active: voiceLike, at: time)
        if event == .began, !transcribing, time >= cooldownUntil {
            (transcribing, heardAt) = (true, time)
            source?.beginTranscribing()
        }
        guard transcribing else { return }
        if let matchedAt {
            if event == .ended || time - matchedAt >= Self.maxDeferral { woke() }
        } else if event == .ended || time - heardAt >= Self.matchWindow {
            endTranscription()
            countDay()
            falseTriggers += 1
            RickLog.info("Wake word: speech without the phrase, \(falseTriggers) today")
        }
    }

    private func listenForBargeIn(voiceLike: Bool, loudness: Float, at time: Double) {
        echo.margin = echoMode() == .cancelling ? EchoGate.cancelledMargin : EchoGate.basicMargin
        let active = echo.isActive(loudness: loudness, speakerLevel: speakerLevel(), measured: speakerMeasured(), voiceLike: voiceLike)
        if let event = ducker.feed(active: active, at: time) {
            let on = event == .began
            if on != ducked { ducked = on; duck(on) }
        }
        guard barge.feed(active: active, at: time) == .began, time >= cooldownUntil else { return }
        cooldownUntil = time + Self.cooldown
        RickLog.info("Barge-in: someone spoke over Rick (\(echo.readout))")
        onBargeIn?()
        if ducked { duck(false) }
        ducked = false
        resetDetectors()
        reconcile()
    }

    private func woke() {
        let request = remainder
        endTranscription()
        activity.reset()
        cooldownUntil = lastFrame + Self.cooldown
        countDay()
        wakes += 1
        RickLog.info("Wake word heard, \(wakes) today")
        onWake?(request)
        reconcile()
    }

    private func endTranscription() {
        guard transcribing else { return }
        (transcribing, matchedAt, remainder) = (false, nil, "")
        source?.endTranscribing()
    }

    /// Starts the tallies over on a new day.
    private func countDay() {
        let today = Calendar.current.startOfDay(for: now())
        guard today != tallyDay else { return }
        (tallyDay, wakes, falseTriggers) = (today, 0, 0)
    }
}

/// Whether this Mac is asleep or this login session is in the background, from the system's own notices.
/// Readable from any thread without a hop to the main actor, which a quit in progress never serves.
final class SystemPresence: Sendable {
    private struct State {
        var asleep = false
        var inactive = false
        var lockChecked: (at: ContinuousClock.Instant, locked: Bool)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {
        watch(NSWorkspace.willSleepNotification) { $0.asleep = true }
        watch(NSWorkspace.didWakeNotification) { $0.asleep = false }
        watch(NSWorkspace.screensDidSleepNotification) { $0.asleep = true }
        watch(NSWorkspace.screensDidWakeNotification) { $0.asleep = false }
        watch(NSWorkspace.sessionDidResignActiveNotification) { $0.inactive = true }
        watch(NSWorkspace.sessionDidBecomeActiveNotification) { $0.inactive = false }
    }

    /// Why the Mac is not in use, or nil. The lock screen is read from the session, since it posts no public notice; the read is repeated at most every few seconds because callers poll.
    var reason: String? {
        if state.withLock(\.asleep) { return String(localized: "Paused while this Mac sleeps.") }
        return screenIsLocked || state.withLock(\.inactive) ? String(localized: "Paused while the screen is locked.") : nil
    }

    private var screenIsLocked: Bool {
        let now = ContinuousClock.now
        if let checked = state.withLock(\.lockChecked), now - checked.at < .seconds(5) { return checked.locked }
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        state.withLock { $0.lockChecked = (now, locked) }
        return locked
    }

    private func watch(_ name: Notification.Name, _ change: @escaping @Sendable (inout State) -> Void) {
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [state] _ in state.withLock(change) }
    }
}
