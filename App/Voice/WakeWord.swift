@preconcurrency import AVFoundation
import Accelerate
import AppKit
import CoreAudio
import Observation
import os
import RHome
import Speech

/// The phrase that opens the notch, and how one transcriber result is read for it.
enum WakePhrase {
    static let text = "Hey Rick"
    /// How the transcriber may write each word of `text`, in order.
    private static let spellings: [Set<String>] = [["hey", "hay"], ["rick", "ric", "rik"]]

    /// What one result holds, ignoring case, accents and punctuation.
    enum Heard: Equatable, Sendable {
        /// No words yet, or only the phrase's first word.
        case nothing
        /// The phrase and nothing else: "Hey, Rick!" and "hay rick" are; "hey Nick", "hey Rickshaw" and "hey Rick, open mail" are not.
        case phrase
        case other
    }

    /// O(words in transcript).
    static func hear(_ transcript: String) -> Heard {
        let heard = transcript.lowercased().folding(options: .diacriticInsensitive, locale: nil).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard heard.count <= spellings.count, zip(heard, spellings).allSatisfy({ $1.contains($0) }) else { return .other }
        return heard.count == spellings.count ? .phrase : .nothing
    }
}

/// Finds the phrase said on its own: a whole result, with no other words for `pause` before it or after it, so "hey, Rick said..." in running speech never wakes.
/// The transcriber reports several results a second while someone talks and none in silence, so the time between results stands for the pause.
struct WakeSpotter {
    /// Not measured.
    static let pause = Duration.milliseconds(700)
    private var lastOther: ContinuousClock.Instant?
    private var pending: (segment: Double, heard: ContinuousClock.Instant)?
    /// Where the result the last wake came from starts: the transcriber reports one result again and again until it is final.
    private var woken: Double?

    /// Notes one result, `segment` being where its audio starts. True when the phrase starts a wait: ask `due` once `pause` has passed.
    mutating func hear(_ heard: WakePhrase.Heard, segment: Double, at now: ContinuousClock.Instant) -> Bool {
        switch heard {
        case .nothing: return false
        case .other:
            lastOther = now
            pending = nil
            return false
        case .phrase:
            guard pending == nil, segment != woken, lastOther.map({ now - $0 >= Self.pause }) ?? true else { return false }
            pending = (segment, now)
            return true
        }
    }

    /// The phrase heard last was followed by `pause` with no other words.
    mutating func due(at now: ContinuousClock.Instant) -> Bool {
        guard let pending, now - pending.heard >= Self.pause else { return false }
        self.pending = nil
        woken = pending.segment
        return true
    }
}

/// Passes audio on only around sound loud enough to be speech, so in a quiet room the transcriber has nothing to work on. O(1) a buffer, holding at most `lead` seconds.
struct LoudnessGate<Item> {
    let threshold: Float
    let lead: Double
    let hangover: Double
    private var held: [(item: Item, seconds: Double)] = []
    private var heldSeconds = 0.0
    private var openFor = 0.0

    init(threshold: Float = WakeListener.quietLevel, lead: Double = WakeListener.lead, hangover: Double = WakeListener.hangover) {
        self.threshold = threshold; self.lead = lead; self.hangover = hangover
    }

    /// What to pass on now, oldest first: what was held and `item` when the sound is loud, `item` alone just after, otherwise nothing.
    mutating func pass(_ item: Item, seconds: Double, decibels: Float) -> [Item] {
        if decibels >= threshold {
            let out = held.map { $0.item } + [item]
            held.removeAll()
            heldSeconds = 0
            openFor = hangover
            return out
        }
        if openFor > 0 {
            openFor -= seconds
            return [item]
        }
        held.append((item, seconds))
        heldSeconds += seconds
        while heldSeconds > lead, held.count > 1 { heldSeconds -= held.removeFirst().seconds }
        return []
    }
}

/// Turns matches into wakes: one per phrase however many partial results repeat it, and none while a match must be ignored.
struct WakeTrigger {
    /// A match this soon after the previous one is the same phrase reported again. Partial results arrive several times a second; not measured.
    static let rearm = Duration.seconds(2)
    private var last: ContinuousClock.Instant?

    /// A blocked match still counts as heard, so the rest of that phrase cannot wake Rick once the block lifts.
    mutating func fire(at now: ContinuousClock.Instant, blocked: Bool) -> Bool {
        let fresh = last.map { now - $0 >= Self.rearm } ?? true
        last = now
        return fresh && !blocked
    }
}

/// Why the wake word is not listening although it is on.
enum WakePause: Equatable, Sendable {
    case away, lowPower, thermal, meeting, talking, speaking, dormant, bluetoothInput

    var label: String {
        switch self {
        case .away: String(localized: "Paused while the screen is locked or asleep.")
        case .lowPower: String(localized: "Paused in Low Power Mode.")
        case .thermal: String(localized: "Paused while the Mac is running hot.")
        case .meeting: String(localized: "Paused while a meeting records.")
        case .talking: String(localized: "Paused while you talk to Rick.")
        case .speaking: String(localized: "Paused while Rick speaks.")
        case .dormant: String(localized: "Paused while the notch is hidden, for example by a full screen app.")
        case .bluetoothInput: String(localized: "Paused while the microphone is a Bluetooth headset, since listening would switch it to call quality. Choose another input in System Settings > Sound to use it.")
        }
    }
}

/// Everything the wake word waits on, read where each lives so a change reaches it without polling.
struct WakeConditions: Equatable, Sendable {
    var enabled = false
    var away = false
    var lowPower = false
    var thermalHot = false
    var meeting = false
    var talking = false
    var speaking = false
    var dormant = false
    var bluetoothInput = false
    /// Reasons to ignore a match, not to stop listening.
    var notchOpen = false
    var computerUse = false
    /// A chat turn is running. Computer use is known only from its first action, so a wake just before it would take the keyboard from the app Rick is about to drive.
    var turnRunning = false

    var pause: WakePause? {
        if away { return .away }
        if lowPower { return .lowPower }
        if thermalHot { return .thermal }
        if meeting { return .meeting }
        if talking { return .talking }
        if speaking { return .speaking }
        if dormant { return .dormant }
        if bluetoothInput { return .bluetoothInput }
        return nil
    }
}

enum WakeState: Equatable {
    case off, starting, listening
    case paused(WakePause)
    case failed(VoiceError)
}

/// "Hey Rick" said on its own opens the notch, as a hover does, with the keyboard in the composer, and does nothing else: it never starts voice input, and what it hears never becomes a message.
/// Recognition runs on this Mac with `SpeechAnalyzer`. Audio passes through `AudioRelay`'s few reused slots and the analyzer's bounded input; each result is checked and dropped at once. Nothing is written, logged or sent.
/// It listens through the shared engine without voice processing, so other audio is not ducked, and holds the microphone, with its orange indicator, while it listens.
@MainActor @Observable
final class WakeWord {
    /// How long a listener whose microphone changed format waits before starting again, so a device that is still settling is not hammered. Not measured.
    static let restartDelay = Duration.seconds(1)

    private(set) var state = WakeState.off
    /// The screen is locked or asleep, the Mac is going to sleep, or another login session is in front. One entry per system notification pair.
    private var awayReasons: Set<Notification.Name> = []
    private var bluetoothInput = WakeWord.defaultInputIsBluetooth
    private var thermalHot = WakeWord.isThermalHot
    /// Bumped to give a stopped or failed listener another try: the default microphone changed, Rick came to the front.
    private var attempt = 0

    @ObservationIgnored private let audio: VoiceAudioEngine
    @ObservationIgnored private let conditions: @MainActor @Sendable () -> WakeConditions
    @ObservationIgnored private let open: @MainActor () -> Void
    @ObservationIgnored private var trigger = WakeTrigger()
    @ObservationIgnored private var spotter = WakeSpotter()
    @ObservationIgnored private var confirming: Task<Void, Never>?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var watching: Task<Void, Never>?

    /// `conditions` supplies everything but what the system reports here: being away and the input device. `open` opens the notch to type.
    init(audio: VoiceAudioEngine, conditions: @escaping @MainActor @Sendable () -> WakeConditions, open: @escaping @MainActor () -> Void) {
        self.audio = audio; self.conditions = conditions; self.open = open
    }

    var current: WakeConditions {
        var current = conditions()
        current.away = !awayReasons.isEmpty
        current.bluetoothInput = bluetoothInput
        current.thermalHot = thermalHot
        return current
    }

    /// Follows its conditions for the life of the app.
    func start() {
        guard watching == nil else { return }
        observeSystem()
        watching = Task { [weak self] in
            guard let self else { return }
            for await (latest, _) in Observations({ (self.current, self.attempt) }) { apply(latest) }
        }
    }

    /// Tries again after a failure the person has since fixed, such as the speech model finishing its download.
    func retry() { attempt += 1 }

    private func apply(_ conditions: WakeConditions) {
        guard conditions.enabled else { return halt(.off) }
        if let pause = conditions.pause { return halt(.paused(pause)) }
        guard listener == nil else { return }
        state = .starting
        listener = Task { [weak self, audio] in
            do {
                try await WakeListener.run(audio: audio, ready: { [weak self] in if self?.state == .starting { self?.state = .listening } },
                                           heard: { [weak self] words, segment, time in self?.hear(words, segment: segment, at: time) })
            } catch {
                guard let self, !Task.isCancelled else { return }
                listener = nil
                guard error as? VoiceError == .deviceChanged else { state = .failed(error as? VoiceError ?? .captureFailed(error.localizedDescription)); return }
                state = .starting
                try? await Task.sleep(for: Self.restartDelay)
                if !Task.isCancelled { attempt += 1 }
            }
        }
    }

    private func halt(_ next: WakeState) {
        let stopping = listener != nil
        // The listener's cancellation handler lets go of the microphone at once, whatever the transcriber is doing.
        listener?.cancel()
        listener = nil
        confirming?.cancel()
        confirming = nil
        spotter = WakeSpotter()
        state = next
        // Talking and speaking go on with the engine; any other pause puts the microphone out now rather than after the warm window.
        if stopping, next != .paused(.talking), next != .paused(.speaking) { audio.coolDown() }
    }

    private func hear(_ words: WakePhrase.Heard, segment: Double, at time: ContinuousClock.Instant) {
        guard state == .listening, spotter.hear(words, segment: segment, at: time) else { return }
        confirming?.cancel()
        confirming = Task { [weak self] in
            try? await Task.sleep(until: time + WakeSpotter.pause, clock: .continuous)
            guard let self, !Task.isCancelled, state == .listening, spotter.due(at: .now) else { return }
            let now = current
            if trigger.fire(at: .now, blocked: now.notchOpen || now.computerUse || now.turnRunning) { open() }
        }
    }

    private func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        let pairs: [(NotificationCenter, Notification.Name, Notification.Name)] = [
            (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
            (DistributedNotificationCenter.default() as NotificationCenter, Notification.Name("com.apple.screenIsLocked"), Notification.Name("com.apple.screenIsUnlocked"))
        ]
        for (center, begins, ends) in pairs {
            for (name, away) in [(begins, true), (ends, false)] {
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if away { _ = self?.awayReasons.insert(begins) } else { _ = self?.awayReasons.remove(begins) } }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attempt += 1 }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalHot = Self.isThermalHot }
        }
        var address = Self.defaultInput
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.bluetoothInput = Self.defaultInputIsBluetooth
                self?.attempt += 1
            }
        }
    }

    /// Serious and critical are where the system starts throttling, so an always-on microphone and analyzer should stand down.
    private static var isThermalHot: Bool { ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue }

    private static let defaultInput = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    /// Opening a Bluetooth headset's microphone moves it to its call profile, which plays everything at phone quality for as long as it stays open.
    static var defaultInputIsBluetooth: Bool {
        var address = defaultInput
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return false }
        address.mSelector = kAudioDevicePropertyTransportType
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}

/// One run of on-device recognition over the microphone, looking only for `WakePhrase`.
enum WakeListener {
    /// How often a running listener checks that microphone access is still allowed: a grant taken away only silences the input. Once a minute.
    static let accessCheck = Duration.seconds(60)
    /// Converted audio waiting for the analyzer, about six seconds; when it falls behind the oldest goes, so memory stays bounded however long it runs.
    static let backlog = 64
    /// Quieter than this, about a still room through a Mac's microphone without voice processing, is taken for silence and never reaches the analyzer. Not measured.
    static let quietLevel: Float = -50
    /// Audio kept from just before the sound rose, so the start of "Hey" reaches the transcriber.
    static let lead = 0.5
    /// Audio still passed on after the sound falls, so the transcriber hears the pause after the phrase and finishes it.
    static let hangover = 1.5
    /// Time the loudness gate spends open shows as `wake.gateOpen` intervals in Instruments, to tune `quietLevel` from.
    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "wake")

    /// Listens until cancelled, calling `heard` with what each result holds, where its audio starts and when it came; the result's text is dropped as soon as it is read.
    /// Throws why it cannot listen, `deviceChanged` when the microphone's format changed, and a microphone error when access is taken away.
    /// Cancelling it lets go of the microphone at once, without waiting for the transcriber.
    @concurrent static func run(audio: VoiceAudioEngine, ready: @escaping @MainActor @Sendable () -> Void,
                                heard: @escaping @MainActor @Sendable (WakePhrase.Heard, Double, ContinuousClock.Instant) -> Void) async throws {
        try checkAccess()
        guard SpeechTranscriber.isAvailable else { throw VoiceError.speechUnavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw VoiceError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        // The model downloads only when the person talks, so the wake word waits for that instead of downloading on its own.
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { throw VoiceError.modelMissing }
        // SpeechDetector keeps the transcriber off noise that passes the loudness gate. It joins only once installed; a missing one is fetched in the background and used from the next start.
        let detector = SpeechDetector()
        let detectorStatus = await AssetInventory.status(forModules: [detector])
        if detectorStatus == .supported { installDetectorOnce() }
        let modules: [any SpeechModule] = detectorStatus == .installed ? [detector, transcriber] : [transcriber]
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else { throw VoiceError.speechUnavailable }
        let analyzer = SpeechAnalyzer(modules: modules)
        let (inputs, builder) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(backlog))
        let (formatChanges, formatChanged) = AsyncStream<Void>.makeStream()
        let relays = OSAllocatedUnfairLock<[AudioRelay]>(initialState: [])
        let lease = OSAllocatedUnfairLock<AudioLease?>(initialState: nil)
        // Safe from any thread and more than once. Nothing in it waits on the analyzer, so stopping never leaves the microphone open.
        let letGo: @Sendable () -> Void = {
            lease.withLock { $0 }?.release()
            builder.finish()
            formatChanged.finish()
        }
        var analyzing = true
        do {
            try await withTaskCancellationHandler {
                let held = try await audio.listen(echo: .never) { format in
                    // Made again when the input format changes; the analyzer's timeline would not follow, so the run starts over.
                    guard relays.withLock({ $0.isEmpty }) else { formatChanged.yield(); return { _, _ in } }
                    let converter = AnalyzerInputConverter(analyzerFormat: analyzerFormat)
                    var gate = LoudnessGate<[AnalyzerInput]>()
                    var openSpan: OSSignpostIntervalState?
                    guard let relay = AudioRelay(format: format, priority: .utility, process: { buffer, time in
                        let converted = (try? converter.convert(buffer, at: time)) ?? []
                        let passed = gate.pass(converted, seconds: Double(buffer.frameLength) / buffer.format.sampleRate, decibels: buffer.decibels)
                        for items in passed {
                            for item in items { builder.yield(item) }
                        }
                        if passed.isEmpty, let span = openSpan {
                            signposter.endInterval("wake.gateOpen", span)
                            openSpan = nil
                        } else if !passed.isEmpty, openSpan == nil {
                            openSpan = signposter.beginInterval("wake.gateOpen")
                        }
                    }) else { formatChanged.yield(); return { _, _ in } }
                    relays.withLock { $0.append(relay) }
                    return relay.push
                }
                lease.withLock { $0 = held }
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: inputs)
                await ready()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await result in transcriber.results {
                            let words = WakePhrase.hear(String(result.text.characters))
                            if words != .nothing { await heard(words, result.range.start.seconds, .now) }
                        }
                    }
                    group.addTask { for await _ in formatChanges { throw VoiceError.deviceChanged } }
                    group.addTask {
                        while true {
                            try await Task.sleep(for: accessCheck)
                            try checkAccess()
                        }
                    }
                    var ended: (any Error)?
                    do { _ = try await group.next() } catch { ended = error }
                    group.cancelAll()
                    letGo()
                    // Only finishing the analyzer is documented to end its results, so it happens before the group waits for that child.
                    analyzing = false
                    await analyzer.cancelAndFinishNow()
                    if let ended { throw ended }
                }
            } onCancel: {
                letGo()
            }
            throw VoiceError.captureFailed(String(localized: "Speech recognition stopped."))
        } catch {
            letGo()
            for relay in relays.withLock({ $0 }) { await relay.close() }
            if analyzing { await analyzer.cancelAndFinishNow() }
            throw error
        }
    }

    private static let detectorInstallTried = OSAllocatedUnfairLock(initialState: false)

    /// One attempt per launch, never retried in a loop and never waited on. Skipped in Low Power Mode, where the next start tries again.
    private static func installDetectorOnce() {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled, !detectorInstallTried.withLock({ let tried = $0; $0 = true; return tried }) else { return }
        Task.detached(priority: .utility) {
            try? await AssetInventory.assetInstallationRequest(supporting: [SpeechDetector()])?.downloadAndInstall()
        }
    }

    private static func checkAccess() throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined: throw VoiceError.micNotAsked
        case .restricted: throw VoiceError.micRestricted
        default: throw VoiceError.micDenied
        }
    }
}

private extension AVAudioPCMBuffer {
    /// Channel 0's level in decibels below full scale; silence is negative infinity.
    var decibels: Float {
        guard frameLength > 0, let samples = floatChannelData?[0] else { return -.infinity }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(frameLength))
        return 20 * log10(rms)
    }
}
