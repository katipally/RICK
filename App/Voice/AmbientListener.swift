import AppKit
import AVFoundation
import Observation
import RHome
import Speech
import os

/// Opens the microphone while Rick speaks so it can be spoken over. With Speak over Rick off the microphone is never opened here.
/// Everything stays on this Mac. Speech bands are all that is analyzed; no audio is kept or transcribed.
/// The microphone is released whenever Rick is not speaking, voice is off, a capture is running, the Mac sleeps or the screen is locked.
@MainActor @Observable
final class AmbientListener {
    enum Status: Equatable {
        case off
        case listening
        case paused(String)
        case unavailable(String)
    }

    static let cooldown = 1.5
    /// Speaking over Rick must last this long to cut it off, and for `duckOnset` of it the voice already drops.
    static let bargeOnset = 0.25
    static let duckOnset = 0.08
    static let duckRelease = 0.5
    /// The loudest band of `BandAnalyzer`, 0...1, above which a frame sounds like a voice.
    static let voiceLevel: Float = 0.15

    private(set) var status = Status.off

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
    @ObservationIgnored private let retry: Duration
    @ObservationIgnored private let poll: Duration
    @ObservationIgnored private var source: (any AmbientAudio)?
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var retryAt: ContinuousClock.Instant?
    /// The switch and the voice problem the last `apply` saw, so a settings write that changes neither keeps the retry delay.
    @ObservationIgnored private var applied = (bargeIn: false, usable: false)
    @ObservationIgnored private var failure = ""
    @ObservationIgnored private var ducker = AmbientListener.duckActivity
    @ObservationIgnored private var barge = AmbientListener.bargeActivity
    @ObservationIgnored private var echo = EchoGate()
    @ObservationIgnored private var ducked = false
    /// Frame time before which speech does not set off another barge-in, so the words that just did are not heard twice while the capture opens.
    @ObservationIgnored private var cooldownUntil = 0.0

    private static var duckActivity: VoiceActivity { VoiceActivity(onset: duckOnset, quiet: duckRelease) }
    private static var bargeActivity: VoiceActivity { VoiceActivity(onset: bargeOnset, quiet: 0) }

    /// `problem` is why listening cannot work right now, or nil. `away` is why this Mac is not in use, or nil. Both are read often, so they must be cheap.
    init(makeSource: @escaping () -> any AmbientAudio, settings: @escaping () -> HandsFreeSettings, problem: @escaping () -> String?,
         voiceIdle: @escaping () -> Bool, speaking: @escaping () -> Bool, speakerLevel: @escaping () -> Float, duck: @escaping (Bool) -> Void,
         speakerMeasured: @escaping () -> Bool = { true }, echoMode: @escaping () -> EchoMode? = { nil }, away: @escaping () -> String? = { nil }, retry: Duration = .seconds(30), poll: Duration = .milliseconds(500)) {
        self.makeSource = makeSource; self.settings = settings; self.problem = problem; self.voiceIdle = voiceIdle; self.speaking = speaking
        self.speakerLevel = speakerLevel; self.speakerMeasured = speakerMeasured; self.echoMode = echoMode; self.duck = duck; self.away = away; self.retry = retry; self.poll = poll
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

    /// Applies the settings now, and keeps checking while Speak over Rick is on, so a change in what is playing, who is talking, or whether the Mac is in use takes effect within `poll`.
    func apply() {
        let current = settings()
        let wanted = (bargeIn: current.bargeIn, usable: problem() == nil)
        if wanted != applied { retryAt = nil; applied = wanted }
        if current.bargeIn {
            if ticker == nil {
                ticker = Task { [weak self, poll] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: poll, tolerance: poll / 4)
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

    /// Opens or releases the microphone to match what is wanted and allowed right now.
    func reconcile() {
        let current = settings()
        guard current.bargeIn else { return hold(.off) }
        if let problem = problem() { return hold(.unavailable(problem)) }
        if let retryAt, ContinuousClock.now < retryAt { return hold(.unavailable(failure)) }
        if let reason = away() { return hold(.paused(reason)) }
        if !voiceIdle() { return hold(.paused(String(localized: "Paused while you talk."))) }
        guard speaking() else { return hold(.paused(String(localized: "Listens while Rick speaks."))) }
        if source == nil { open() }
        setStatus(.listening)
    }

    private func hold(_ next: Status) {
        release()
        setStatus(next)
    }

    private func setStatus(_ next: Status) { if status != next { status = next } }

    private func open() {
        let fresh = makeSource()
        source = fresh
        resetDetectors()
        cooldownUntil = 0
        let events = fresh.start()
        consumer = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                handle(event)
            }
        }
    }

    private func release() {
        consumer?.cancel()
        consumer = nil
        resetDetectors()
        guard let old = source else { return }
        source = nil
        Task.detached { old.stop() }
    }

    private func resetDetectors() {
        (ducker, barge) = (Self.duckActivity, Self.bargeActivity)
        echo.reset()
        if ducked { ducked = false; duck(false) }
    }

    private func handle(_ event: AmbientEvent) {
        switch event {
        case .frame(let bands, let loudness, let time):
            listenForBargeIn(voiceLike: bands.max() > Self.voiceLevel, loudness: loudness, at: time)
        case .failed(let message):
            RickLog.error("Listening for speech over Rick stopped: \(message)")
            failure = message
            retryAt = ContinuousClock.now + retry
            reconcile()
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
