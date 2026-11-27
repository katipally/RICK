import CoreAudio
import EventKit
import Foundation
import RHome
import Synchronization

/// The detector's decisions as a pure function of what it is shown, so the clock and Core Audio stay outside it.
struct DetectorState {
    /// How long an app must hold the microphone before it counts, so a blip never prompts.
    static let stableFor: TimeInterval = 5
    /// A browser holding the microphone while no address can be read counts after this long, which outlasts a voice search.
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

    /// `inputs` are the apps holding the microphone now, `windows` the apps showing a call window (accessibility, empty without the grant), `events` the calendar's window,
    /// `url` the focused window's address (read only when a browser needs it), nil when none can be read.
    mutating func step(now: Date, inputs: [MeetingApps.App], windows: [MeetingApps.App] = [], events: [UpcomingEvent], url: () -> URL?) -> [MeetingSignal] {
        var out: [MeetingSignal] = []
        let active = Set(inputs.map(\.bundleID)), shown = Set(windows.map(\.bundleID))
        holding = holding.filter { active.contains($0.key) }
        offered.formIntersection(active.union(shown))
        offeredEvents.formIntersection(events.map(\.id))
        for app in inputs where holding[app.bundleID] == nil { holding[app.bundleID] = now }

        let live = events.filter { !$0.allDay && $0.hasLink && now >= $0.start.addingTimeInterval(-Self.eventLead) && now < $0.end }
        for app in windows where offered.insert(app.bundleID).inserted { out.append(.started(candidate(app, live.first))); if let event = live.first { offeredEvents.insert(event.id) } }
        var address: URL?, addressRead = false
        for app in inputs where !offered.contains(app.bundleID) {
            let held = now.timeIntervalSince(holding[app.bundleID] ?? now)
            guard held >= Self.stableFor else { continue }
            if app.isBrowser, live.isEmpty {
                if !addressRead { (address, addressRead) = (url(), true) }
                if let address { if !MeetingLinks.isMeeting(address) { continue } } else if held < Self.unreadableFor { continue }
            }
            offered.insert(app.bundleID)
            if let event = live.first { offeredEvents.insert(event.id) }
            out.append(.started(candidate(app, live.first)))
        }
        for event in live where offeredEvents.insert(event.id).inserted {
            out.append(.started(MeetingCandidate(source: .calendar, appName: "Calendar", bundleID: nil, title: event.title, eventID: event.id, eventEnd: event.end)))
        }

        if let candidate = tracked {
            if let bundleID = candidate.bundleID {
                if active.contains(bundleID) || shown.contains(bundleID) { releasedSince = nil } else {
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

    private func candidate(_ app: MeetingApps.App, _ event: UpcomingEvent?) -> MeetingCandidate {
        MeetingCandidate(source: app.isBrowser ? .browser : .callApp, appName: app.name, bundleID: app.bundleID, title: event?.title ?? "\(app.name) call", eventID: event?.id, eventEnd: event?.end)
    }

    /// Seconds from `now` until this state next changes by time alone (a hold turning stable, a grace running out, an event's lead or end), nil when nothing is pending.
    /// O(held apps + events).
    func nextWake(now: Date, events: [UpcomingEvent]) -> TimeInterval? {
        var times: [Date] = []
        for (id, since) in holding where !offered.contains(id) { times += [since + Self.stableFor, since + Self.unreadableFor] }
        if let releasedSince { times.append(releasedSince + Self.releaseGrace) }
        if let end = tracked?.eventEnd { times.append(end) }
        for event in events where !event.allDay && event.start.addingTimeInterval(-Self.eventLead) > now && event.hasLink { times.append(event.start.addingTimeInterval(-Self.eventLead)) }
        return times.filter { $0 > now }.min()?.timeIntervalSince(now)
    }
}

/// Watches for calls without polling. Four signals each wake one evaluation: Core Audio listeners (the default input device running, which device that is, and each process
/// object's input flag, so the app holding the microphone is read once per change), accessibility observers on the running call apps (`CallWindowWatcher`), the calendar's change
/// notification, and one timer set for the next moment time alone changes the answer. With nothing held, no call window and no event ahead, no timer exists. Nothing here opens audio.
///
/// A call window (accessibility) or a dedicated call app holding the microphone prompts on its own. A browser prompts on a call address in its window, or on the microphone only
/// when a live calendar link or the focused window's address agrees, because voice search uses the microphone too. A candidate that was offered is not offered again until its
/// app lets go of the microphone and closes its call window. Without the Accessibility grant the microphone and calendar signals carry detection alone.
final class MeetingDetector: Sendable {
    /// How long a fetched calendar window is trusted when no change notification arrives; the app fetches a day ahead.
    static let calendarRefresh: Duration = .seconds(12 * 3_600)

    private struct Running {
        var systemListener: AudioPropertyListener
        var defaultInputListener: AudioPropertyListener
        var inputListener: AudioPropertyListener?
        var processListeners: [AudioObjectID: AudioPropertyListener] = [:]
        var storeObserver: NSObjectProtocol
        var wake: Task<Void, Never>?
        var calendar: Task<Void, Never>?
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
    private let queue = DispatchQueue(label: "com.katipally.rick.meetings.detector", qos: .utility)
    private let windows: CallWindowWatcher?
    private let calendar: @Sendable () async -> [UpcomingEvent]
    private let focusedURL: @Sendable () -> URL?
    private let processes: @Sendable () -> [AudioProcess]
    private let now: @Sendable () -> Date

    init(calendar: @escaping @Sendable () async -> [UpcomingEvent], focusedURL: @escaping @Sendable () -> URL? = { nil },
         processes: @escaping @Sendable () -> [AudioProcess] = { AudioProcesses.snapshot(inputOnly: true) }, now: @escaping @Sendable () -> Date = { Date() },
         windows: CallWindowWatcher? = CallWindowWatcher()) {
        (signals, output) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        self.calendar = calendar
        self.focusedURL = focusedURL
        self.processes = processes
        self.now = now
        self.windows = windows
    }

    func start() {
        let began = core.withLock { state -> Bool in
            guard state.running == nil else { return false }
            state.running = Running(
                systemListener: AudioPropertyListener(object: CoreAudioObject.system, selector: kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in self?.evaluate() },
                defaultInputListener: AudioPropertyListener(object: CoreAudioObject.system, selector: kAudioHardwarePropertyDefaultInputDevice, queue: queue) { [weak self] in
                    self?.watchInputDevice()
                    self?.evaluate()
                },
                storeObserver: NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: nil) { [weak self] _ in self?.refreshCalendar() })
            return true
        }
        guard began else { return }
        windows?.start { [weak self] in
            guard let self else { return }
            queue.async { [weak self] in self?.evaluate() }
        }
        watchInputDevice()
        refreshCalendar()
        evaluate()
    }

    /// Stops watching. Whatever was being tracked is forgotten, and no signal follows.
    func stop() {
        let running = core.withLock { core -> Running? in
            defer { core.running = nil; core.events = []; core.detector = DetectorState() }
            return core.running
        }
        windows?.stop()
        guard let running else { return }
        running.wake?.cancel()
        running.calendar?.cancel()
        NotificationCenter.default.removeObserver(running.storeObserver)
        running.systemListener.cancel()
        running.defaultInputListener.cancel()
        running.inputListener?.cancel()
        running.processListeners.values.forEach { $0.cancel() }
    }

    /// Ends the signal stream for good.
    func finish() {
        stop()
        output.finish()
    }

    /// Watches `candidate` so `.ended` follows when its app lets go of the microphone and closes its call window, or its event ends; nil stops watching.
    func track(_ candidate: MeetingCandidate?) {
        core.withLock { $0.detector.track(candidate) }
        evaluate()
    }

    func evaluate() {
        let held = processes()
        let apps = Dictionary(held.compactMap { process in MeetingApps.match(process.bundleID).map { ($0.bundleID, $0) } }, uniquingKeysWith: { first, _ in first })
        let shown = windows?.calls() ?? []
        let current = now()
        let (signals, delay) = core.withLock { core -> ([MeetingSignal], TimeInterval?) in
            guard core.running != nil else { return ([], nil) }
            let signals = core.detector.step(now: current, inputs: Array(apps.values), windows: shown, events: core.events, url: focusedURL)
            return (signals, core.detector.nextWake(now: current, events: core.events))
        }
        signals.forEach { output.yield($0) }
        schedule(after: delay)
        watchProcesses()
    }

    /// Replaces the one timer with a wake after `delay`, or none.
    private func schedule(after delay: TimeInterval?) {
        core.withLock { core in
            core.running?.wake?.cancel()
            core.running?.wake = delay.map { delay in
                Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay / 5))
                    guard !Task.isCancelled else { return }
                    self?.evaluate()
                }
            }
        }
    }

    /// Reads the calendar now and again after `calendarRefresh`; a change notification restarts it. The window it reads is the app's, so the wake times come from the events themselves.
    private func refreshCalendar() {
        core.withLock { core in
            core.running?.calendar?.cancel()
            core.running?.calendar = Task.detached(priority: .utility) { [weak self, source = calendar] in
                while !Task.isCancelled {
                    let events = await source()
                    guard !Task.isCancelled else { return }
                    self?.core.withLock { $0.events = events }
                    self?.evaluate()
                    try? await Task.sleep(for: Self.calendarRefresh, tolerance: .seconds(600))
                }
            }
        }
    }

    /// Listens to whether the default input device is running, and to which device that is. O(1).
    private func watchInputDevice() {
        let device = CoreAudioObject.defaultDevice(input: true)
        core.withLock { core in
            core.running?.inputListener?.cancel()
            core.running?.inputListener = device.map { AudioPropertyListener(object: $0, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, queue: queue) { [weak self] in self?.evaluate() } }
        }
    }

    /// Listens to each process object's microphone flag so a call that starts is seen at once. O(P) to compare the process list with the listened set.
    private func watchProcesses() {
        let objects = Set(CoreAudioObject.array(CoreAudioObject.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        core.withLock { core in
            guard var running = core.running else { return }
            for gone in running.processListeners.keys where !objects.contains(gone) { running.processListeners.removeValue(forKey: gone)?.cancel() }
            for object in objects where running.processListeners[object] == nil {
                running.processListeners[object] = AudioPropertyListener(object: object, selector: kAudioProcessPropertyIsRunningInput, queue: queue) { [weak self] in self?.evaluate() }
            }
            core.running = running
        }
    }
}
