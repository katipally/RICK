@preconcurrency import AVFoundation
import Observation
import os
import RHome

/// How speaking over Rick is told apart from Rick's own voice coming back through the speakers.
enum EchoMode: Equatable, Sendable {
    /// The system removes what the speakers play from what the microphone hears.
    case cancelling
    /// Voice processing could not start, so only loudness separates the two.
    case basic
}

/// What the shared engine needs from audio: speech to play, and the microphone to hear.
struct VoiceNeed: OptionSet, Sendable {
    let rawValue: Int
    static let output = VoiceNeed(rawValue: 1)
    /// The microphone with voice processing where it works, so Rick's own voice is taken out.
    static let input = VoiceNeed(rawValue: 2)
    /// The microphone without voice processing, which would duck other audio and cost power for as long as a long-running listener holds it. `input` wins when both are wanted.
    static let plainInput = VoiceNeed(rawValue: 4)
}

/// When a microphone user needs Rick's own voice taken out of what it hears.
enum EchoNeed: Sendable {
    case always
    /// Only if Rick is speaking or about to when the microphone opens: speech is queued or being made, or `replyUnderWay` says a spoken reply has more to come. The choice holds for the lease.
    case whileSpeaking
    case never
}

/// Runs on the audio thread, one call at a time, so it may keep state of its own without a lock. The buffer is reused for the next call, so a handler copies what it keeps.
typealias InputHandler = (AVAudioPCMBuffer, AVAudioTime) -> Void

/// What a graph reports back. `input` is set only when the microphone is wanted and gets mono buffers.
struct AudioHooks: @unchecked Sendable {
    var input: InputHandler?
    var level: @Sendable (Float) -> Void
    var played: @Sendable (UInt64) -> Void
    var changed: @Sendable () -> Void
}

/// The hardware behind `VoiceAudioEngine`, so tests need none. Starting can take a second with voice processing, so it is awaited.
/// `schedule` and `cancelScheduled` return at once and keep their order relative to `start` and `stop`.
protocol AudioGraph: Sendable {
    /// Builds a fresh graph and starts it. Returns the format `hooks.input` receives, or nil without input.
    func start(voiceProcessing: Bool, hooks: AudioHooks) async throws -> AVAudioFormat?
    func stop() async
    func schedule(_ buffer: AVAudioPCMBuffer, token: UInt64)
    func cancelScheduled()
}

/// The microphone tap's subscribers. The tap copies the list under a short lock and runs each handler outside it, and allocates nothing.
final class InputFanOut: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [(id: Int, run: InputHandler)] = []

    func deliver(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        let current = lock.withLock { handlers }
        for entry in current { entry.run(buffer, time) }
    }

    /// Adds or replaces the handler for `id`, or removes it when `run` is nil.
    func set(_ id: Int, _ run: InputHandler?) {
        lock.withLock {
            handlers.removeAll { $0.id == id }
            if let run { handlers.append((id, run)) }
        }
    }
}

/// One user of the shared engine. Releasing the last one lets the engine stop. Safe to call from any thread, and more than once.
final class AudioLease: Sendable {
    private let id: Int
    private let drop: @Sendable (Int) -> Void
    private let released = OSAllocatedUnfairLock(initialState: false)

    fileprivate init(id: Int, drop: @escaping @Sendable (Int) -> Void) { self.id = id; self.drop = drop }

    func release() {
        guard released.withLock({ let was = $0; $0 = true; return !was }) else { return }
        drop(id)
    }

    deinit { release() }
}

/// The one audio engine in the app. Speech plays through its player node, and the microphone is tapped once and shared, so with voice processing on
/// the system knows everything Rick plays and takes it out of what the microphone hears.
/// It runs while a lease is held and stays warm for `warmWindow` after the last is released, so the next press or reply starts at once; then it stops and the microphone indicator goes out.
/// When voice processing cannot start it runs without it (`echo` is `.basic`).
/// When the system reconfigures the audio hardware the engine rebuilds itself, and speech that was still waiting to play goes on from where its buffer began.
@MainActor @Observable
final class VoiceAudioEngine {
    /// How long the engine, and the microphone if it had one, keeps running after its last lease is released.
    static let warmWindow = Duration.seconds(10)
    /// Phonon's rate. Every voice is converted to it, so one player node serves them all.
    static let playbackRate = 24_000.0
    static let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: playbackRate, channels: 1, interleaved: false)!
    /// The meter reads this many decibels below full scale as 0 and the top of this range as 1, which is where speech sits.
    private static let floorDecibels: Float = -50
    private static let rangeDecibels: Float = 40
    /// Voice processing that has the system reconfigure this often within the window is given up for the basic gate.
    private static let churnLimit = 4
    private static let churnWindow = Duration.seconds(10)

    /// How loud the speakers are, smoothed, from 0 to 1.
    private(set) var level: Float = 0
    /// How the last microphone session told Rick's voice from the person's, or nil before one ran.
    private(set) var echo: EchoMode?
    /// Why the last start failed, until the next one succeeds.
    private(set) var failure: (any Error)?
    var isRunning: Bool { running != nil }
    /// True while a spoken reply may still say more though nothing plays, as before its first sentence or between two. Read on the main actor when a microphone opens.
    @ObservationIgnored var replyUnderWay: @MainActor () -> Bool = { false }
    /// The microphone is open now, so a lease taken for it starts nothing.
    var hasMicrophone: Bool { running?.input == true }

    private struct Running {
        let input: Bool
        let processed: Bool
        let format: AVAudioFormat?
        /// A processed microphone left warm by dictation is restarted plain, so a long-running listener never keeps voice processing on.
        func satisfies(_ need: VoiceNeed, processing: Bool) -> Bool {
            if need.contains(.input) { return input && processed == processing }
            if need.contains(.plainInput) { return input && !processed }
            return true
        }
    }

    private struct Subscriber {
        let make: (AVAudioFormat) -> InputHandler
        var format: AVAudioFormat?
    }

    private struct Item {
        var token: UInt64
        let buffer: AVAudioPCMBuffer
        let played: @MainActor () -> Void
    }

    @ObservationIgnored private let graph: any AudioGraph
    @ObservationIgnored private let idleGrace: Duration
    @ObservationIgnored private let fanOut = InputFanOut()
    @ObservationIgnored private var needs: [Int: VoiceNeed] = [:]
    @ObservationIgnored private var subscribers: [Int: Subscriber] = [:]
    @ObservationIgnored private var running: Running?
    /// The need the last start was made for, so a start that gave less than asked is not repeated until something changes.
    @ObservationIgnored private var tried: VoiceNeed?
    @ObservationIgnored private var inflight: [Item] = [] {
        didSet {
            let busy = !inflight.isEmpty
            playing.withLock { $0 = busy }
            if !busy, level != 0 { level = 0 }
        }
    }
    /// Mirrors `inflight` for the audio thread, so the meter hops to the main actor only while something plays.
    @ObservationIgnored private let playing = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var idle: Task<Void, Never>?
    @ObservationIgnored private var idleDue = false
    /// Set by `coolDown` while a lease still holds the engine: the engine stops the moment the last one goes.
    @ObservationIgnored private var coolWhenFree = false
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var nextToken: UInt64 = 0
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var changeCount = 0
    @ObservationIgnored private var changes: [ContinuousClock.Instant] = []
    @ObservationIgnored private var voiceProcessingUnstable = false

    init(graph: (any AudioGraph)? = nil, idleGrace: Duration = VoiceAudioEngine.warmWindow) {
        self.graph = graph ?? AudioHardware(playbackFormat: Self.playbackFormat)
        self.idleGrace = idleGrace
    }

    // MARK: Leases

    func acquireSpeaking() -> AudioLease { register(.output) }

    /// Starts the engine for speech that is about to be queued and lets go at once, so it stays up for the idle grace and no longer.
    func prewarm() { acquireSpeaking().release() }

    /// Holds the engine and the microphone and sends each mono buffer to the handler `make` returns. `make` runs again, off the audio thread, if the input format changes.
    /// Throws when the microphone cannot start.
    func listen(echo: EchoNeed = .always, _ make: @escaping (AVAudioFormat) -> InputHandler) async throws -> AudioLease {
        let processed = echo == .always || echo == .whileSpeaking && (!inflight.isEmpty || wanted.contains(.output) || replyUnderWay())
        let lease = register(processed ? .input : .plainInput, make: make)
        await settled()
        guard running?.input == true else {
            lease.release()
            if let failure = failure as? VoiceError { throw failure }
            throw failure.map { VoiceError.captureFailed($0.localizedDescription) } ?? VoiceError.noInput
        }
        refreshHandlers()
        return lease
    }

    /// Returns once the engine has finished starting, or failed to.
    func settled() async { await settling?.value }

    /// Stops as soon as nothing holds the engine, instead of waiting out the warm window. A lease taken later cancels it.
    func coolDown() {
        coolWhenFree = true
        guard wanted.isEmpty else { return }
        coolWhenFree = false
        idleDue = true
        reconcile()
    }

    // MARK: Playback

    /// Plays `buffer` after what is already queued. `played` runs once it has been heard, or when the engine could not start. Cancelled audio never calls it.
    func play(_ buffer: AVAudioPCMBuffer, played: @escaping @MainActor () -> Void) {
        nextToken += 1
        inflight.append(Item(token: nextToken, buffer: buffer, played: played))
        if running != nil { graph.schedule(buffer, token: nextToken) }
    }

    func cancelPlayback() {
        inflight = []
        level = 0
        if running != nil { graph.cancelScheduled() }
    }

    func buffer(of samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.playbackFormat, frameCapacity: AVAudioFrameCount(samples.count)), let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }

    // MARK: Keeping the engine matched to what is wanted

    private var wanted: VoiceNeed { needs.values.reduce([]) { $0.union($1) } }

    private func register(_ need: VoiceNeed, make: ((AVAudioFormat) -> InputHandler)? = nil) -> AudioLease {
        nextID += 1
        let id = nextID
        needs[id] = need
        if let make { subscribers[id] = Subscriber(make: make) }
        tried = nil
        coolWhenFree = false
        resetIdle()
        reconcile()
        return AudioLease(id: id) { [weak self, fanOut] id in
            fanOut.set(id, nil)
            Task { @MainActor in self?.drop(id) }
        }
    }

    private func drop(_ id: Int) {
        needs[id] = nil
        subscribers[id] = nil
        tried = nil
        resetIdle()
        if coolWhenFree, wanted.isEmpty { coolWhenFree = false; idleDue = true }
        reconcile()
    }

    private func resetIdle() {
        idle?.cancel()
        idle = nil
        idleDue = false
    }

    private func reconcile() {
        guard settling == nil else { return }
        settling = Task {
            await settle()
            settling = nil
        }
    }

    /// Starts, restarts or stops the graph until it matches what is wanted. Nothing suspends between its last check and `settling = nil`, so a change is never missed.
    private func settle() async {
        while true {
            let wanted = wanted
            if wanted.isEmpty {
                guard running != nil else { return }
                guard idleDue else {
                    if idle == nil { idle = Task { await goIdle() } }
                    return
                }
                await halt()
            } else if tried == wanted || running?.satisfies(wanted, processing: !voiceProcessingUnstable) == true {
                return
            } else {
                await begin(wanted)
            }
        }
    }

    private func goIdle() async {
        try? await Task.sleep(for: idleGrace)
        guard !Task.isCancelled else { return }
        idleDue = true
        reconcile()
    }

    private func halt() async {
        resetIdle()
        epoch += 1
        await graph.stop()
        running = nil
        level = 0
    }

    private func begin(_ wanted: VoiceNeed) async {
        tried = wanted
        failure = nil
        let input = !wanted.isDisjoint(with: [.input, .plainInput])
        var attempts: [(voiceProcessing: Bool, input: Bool)] = []
        if input {
            if wanted.contains(.input), !voiceProcessingUnstable { attempts.append((true, true)) }
            attempts.append((false, true))
        }
        // The microphone can be missing while speech still has somewhere to go.
        if !input || wanted.contains(.output) { attempts.append((false, false)) }
        for attempt in attempts {
            epoch += 1
            let hooks = hooks(input: attempt.input, epoch: epoch)
            let seen = changeCount
            do {
                let format = try await graph.start(voiceProcessing: attempt.voiceProcessing, hooks: hooks)
                guard changeCount == seen else {
                    running = nil
                    tried = nil
                    // Every lease may have gone while the graph started, and nothing else would stop it.
                    if needs.isEmpty { await graph.stop() }
                    return
                }
                running = Running(input: attempt.input, processed: attempt.voiceProcessing, format: format)
                if attempt.input, wanted.contains(.input) { announce(attempt.voiceProcessing ? .cancelling : .basic, failure: failure) }
                resume()
                return
            } catch {
                failure = error
                RickLog.error("Voice audio could not start\(attempt.voiceProcessing ? " with voice processing" : "", privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            }
        }
        running = nil
        let dropped = inflight
        inflight = []
        for item in dropped { item.played() }
    }

    private func announce(_ mode: EchoMode, failure: (any Error)?) {
        echo = mode
        switch mode {
        case .cancelling: RickLog.info("Voice audio: echo cancellation on")
        case .basic: RickLog.info("Voice audio: basic barge-in, voice processing is off\(failure.map { " (\(RickLog.kind($0)))" } ?? "", privacy: .public)")
        }
    }

    private func resume() {
        failure = nil
        for index in inflight.indices {
            nextToken += 1
            inflight[index].token = nextToken
            graph.schedule(inflight[index].buffer, token: nextToken)
        }
        refreshHandlers()
    }

    private func refreshHandlers() {
        guard let format = running?.format else { return }
        for (id, subscriber) in subscribers where subscriber.format?.sampleRate != format.sampleRate {
            subscribers[id]?.format = format
            fanOut.set(id, subscriber.make(format))
        }
    }

    private func hooks(input: Bool, epoch: Int) -> AudioHooks {
        var tap: InputHandler?
        if input { tap = { [fanOut] buffer, time in fanOut.deliver(buffer, time) } }
        return AudioHooks(input: tap,
                          level: { [weak self, playing] rms in
                              guard playing.withLock({ $0 }) else { return }
                              Task { @MainActor in self?.measure(rms) }
                          },
                          played: { [weak self] token in Task { @MainActor in self?.played(token) } },
                          changed: { [weak self] in Task { @MainActor in self?.configurationChanged(epoch) } })
    }

    private func played(_ token: UInt64) {
        guard let index = inflight.firstIndex(where: { $0.token == token }) else { return }
        inflight.remove(at: index).played()
    }

    private func measure(_ rms: Float) {
        guard running != nil else { return }
        let heard = rms > 0 && !inflight.isEmpty ? min(max((20 * log10(rms) - Self.floorDecibels) / Self.rangeDecibels, 0), 1) : 0
        let next = level + (heard - level) * (heard > level ? 0.6 : 0.25)
        let settled = next < 0.01 ? 0 : next
        if settled != level { level = settled }
    }

    /// The system stopped the graph because a device or its format changed. It is rebuilt, and with voice processing churning, rebuilt without it.
    private func configurationChanged(_ from: Int) {
        guard from == epoch else { return }
        let now = ContinuousClock.now
        changes = changes.filter { now - $0 < Self.churnWindow } + [now]
        if changes.count >= Self.churnLimit, !voiceProcessingUnstable, echo == .cancelling {
            voiceProcessingUnstable = true
            RickLog.error("Voice audio: voice processing keeps restarting, using basic barge-in")
        }
        changeCount += 1
        running = nil
        tried = nil
        reconcile()
    }
}
