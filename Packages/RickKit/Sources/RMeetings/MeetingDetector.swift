import CoreAudio
import Foundation
import RHome
import Synchronization

/// The detector's decisions as a pure function of what it is shown, so the clock and Core Audio stay outside it.
struct DetectorState {
    /// How long an app must hold the microphone before it counts, so a blip never prompts.
    static let stableFor: TimeInterval = 5
    /// A browser holding the microphone while no address can be read (Time Travel off, another app in front) counts after this long, which outlasts a voice search.
    static let unreadableFor: TimeInterval = 20
    /// A calendar event with a link counts from this long before it starts.
    static let eventLead: TimeInterval = 120
    /// How long the tracked app may let go of the microphone before the call counts as over: a mute or a reconnect is not a hang-up.
    static let releaseGrace: TimeInterval = 20

    /// First time each app was seen holding the microphone this time.
    private var holding: [String: Date] = [:]
    /// Apps already offered while they keep holding the microphone; letting go re-arms them.
    private var offered: Set<String> = []
    private var offeredEvents: Set<String> = []
    private var tracked: MeetingCandidate?
    private var releasedSince: Date?

    mutating func track(_ candidate: MeetingCandidate?) {
        tracked = candidate
        releasedSince = nil
    }

    /// `inputs` are the apps holding the microphone now, `events` the calendar's window, `url` the focused window's address (read only when a browser needs it), nil when none can be read.
    mutating func step(now: Date, inputs: [MeetingApps.App], events: [UpcomingEvent], url: () -> URL?) -> [MeetingSignal] {
        var out: [MeetingSignal] = []
        let active = Set(inputs.map(\.bundleID))
        holding = holding.filter { active.contains($0.key) }
        offered.formIntersection(active)
        offeredEvents.formIntersection(events.map(\.id))
        for app in inputs where holding[app.bundleID] == nil { holding[app.bundleID] = now }

        let live = events.filter { !$0.allDay && $0.hasLink && now >= $0.start.addingTimeInterval(-Self.eventLead) && now < $0.end }
        var address: URL?, addressRead = false
        for app in inputs where !offered.contains(app.bundleID) {
            let held = now.timeIntervalSince(holding[app.bundleID] ?? now)
            guard held >= Self.stableFor else { continue }
            if app.isBrowser, live.isEmpty {
                if !addressRead { (address, addressRead) = (url(), true) }
                if let address { if !MeetingLinks.isMeeting(address) { continue } } else if held < Self.unreadableFor { continue }
            }
            offered.insert(app.bundleID)
            let event = live.first
            if let event { offeredEvents.insert(event.id) }
            out.append(.started(MeetingCandidate(source: app.isBrowser ? .browser : .callApp, appName: app.name, bundleID: app.bundleID, title: event?.title ?? "\(app.name) call",
                                                 eventID: event?.id, eventEnd: event?.end)))
        }
        for event in live where offeredEvents.insert(event.id).inserted {
            out.append(.started(MeetingCandidate(source: .calendar, appName: "Calendar", bundleID: nil, title: event.title, eventID: event.id, eventEnd: event.end)))
        }

        if let candidate = tracked {
            if let bundleID = candidate.bundleID {
                if active.contains(bundleID) { releasedSince = nil } else {
                    let since = releasedSince ?? now
                    releasedSince = since
                    if now.timeIntervalSince(since) >= Self.releaseGrace { out.append(.ended(.appReleased)); track(nil) }
                }
            } else if let end = candidate.eventEnd, now >= end {
                out.append(.ended(.eventEnded))
                track(nil)
            }
        }
        return out
    }
}

/// Watches for calls. A call app or browser holding the microphone is read from Core Audio per process (property listeners wake it at once, a 2 s poll covers listeners
/// that do not fire); a calendar event with a meeting link comes from the injected closure. Nothing here opens audio.
///
/// A dedicated call app prompts on its own. A browser prompts only when a live calendar link or the focused window's address agrees, because voice search uses the microphone too.
/// A candidate that was offered is not offered again until its app lets go of the microphone.
final class MeetingDetector: Sendable {
    static let pollEvery: Duration = .seconds(2)
    static let calendarEvery: Duration = .seconds(30)

    private struct Running {
        var poll: Task<Void, Never>
        var calendar: Task<Void, Never>
        var systemListener: AudioPropertyListener
        var processListeners: [AudioObjectID: AudioPropertyListener] = [:]
    }

    private struct Core {
        var detector = DetectorState()
        var events: [UpcomingEvent] = []
        var running: Running?
    }

    /// One consumer, for the detector's whole life: iterating cancels it, and a cancelled stream does not come back.
    let signals: AsyncStream<MeetingSignal>
    private let output: AsyncStream<MeetingSignal>.Continuation
    private let core = Mutex(Core())
    private let queue = DispatchQueue(label: "com.rick.meetings.detector", qos: .utility)
    private let calendar: @Sendable () async -> [UpcomingEvent]
    private let focusedURL: @Sendable () -> URL?
    private let processes: @Sendable () -> [AudioProcess]
    private let now: @Sendable () -> Date

    init(calendar: @escaping @Sendable () async -> [UpcomingEvent], focusedURL: @escaping @Sendable () -> URL?,
         processes: @escaping @Sendable () -> [AudioProcess] = { AudioProcesses.snapshot(inputOnly: true) }, now: @escaping @Sendable () -> Date = { Date() }) {
        (signals, output) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        self.calendar = calendar
        self.focusedURL = focusedURL
        self.processes = processes
        self.now = now
    }

    func start() {
        core.withLock { state in
            guard state.running == nil else { return }
            let wake: @Sendable () -> Void = { [weak self] in self?.evaluate() }
            state.running = Running(
                poll: Task.detached(priority: .utility) { [weak self] in
                    while !Task.isCancelled {
                        self?.evaluate()
                        try? await Task.sleep(for: Self.pollEvery)
                    }
                },
                calendar: Task.detached(priority: .utility) { [weak self] in
                    while !Task.isCancelled, let source = self?.calendar {
                        let events = await source()
                        self?.core.withLock { $0.events = events }
                        try? await Task.sleep(for: Self.calendarEvery)
                    }
                },
                systemListener: AudioPropertyListener(object: CoreAudioObject.system, selector: kAudioHardwarePropertyProcessObjectList, queue: queue, handler: wake))
        }
    }

    /// Stops watching. Whatever was being tracked is forgotten, and no signal follows.
    func stop() {
        let running = core.withLock { core -> Running? in
            defer { core.running = nil; core.events = []; core.detector = DetectorState() }
            return core.running
        }
        running?.poll.cancel()
        running?.calendar.cancel()
        running?.systemListener.cancel()
        running?.processListeners.values.forEach { $0.cancel() }
    }

    /// Ends the signal stream for good.
    func finish() {
        stop()
        output.finish()
    }

    /// Watches `candidate` so `.ended` follows when its app lets go of the microphone or its event ends; nil stops watching.
    func track(_ candidate: MeetingCandidate?) {
        core.withLock { $0.detector.track(candidate) }
    }

    private func evaluate() {
        let held = processes()
        let apps = Dictionary(held.compactMap { process in MeetingApps.match(process.bundleID).map { ($0.bundleID, $0) } }, uniquingKeysWith: { first, _ in first })
        let current = now()
        let signals = core.withLock { core -> [MeetingSignal] in
            guard core.running != nil else { return [] }
            return core.detector.step(now: current, inputs: Array(apps.values), events: core.events, url: focusedURL)
        }
        signals.forEach { output.yield($0) }
        watchProcesses()
    }

    /// Listens to each process object's microphone flag so a call that starts is seen at once; the poll still runs because Core Audio may not notify.
    /// O(P) to compare the process list with the listened set.
    private func watchProcesses() {
        let objects = Set(CoreAudioObject.array(CoreAudioObject.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        let wake: @Sendable () -> Void = { [weak self] in self?.evaluate() }
        core.withLock { core in
            guard var running = core.running else { return }
            for gone in running.processListeners.keys where !objects.contains(gone) { running.processListeners.removeValue(forKey: gone)?.cancel() }
            for object in objects where running.processListeners[object] == nil {
                running.processListeners[object] = AudioPropertyListener(object: object, selector: kAudioProcessPropertyIsRunningInput, queue: queue, handler: wake)
            }
            core.running = running
        }
    }
}
