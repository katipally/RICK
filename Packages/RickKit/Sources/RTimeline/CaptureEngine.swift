import CoreGraphics
import Foundation
import RComputer
import RHome

/// The capture loop: turns triggers into frames and segments. All mutable state lives here, so one capture runs at a time and so does one OCR.
actor CaptureEngine {
    private struct OpenSegment {
        var id: Int64
        var key: SegmentKey
        var start: Date
        var text = SegmentText()
        var signature: PixelSignature?
        var source = NewFrame.TextSource.none
    }

    /// Gaps that belong to the whole machine, so the next tick ends them as soon as the cause clears.
    private static let machineGaps: Set<String> = ["paused", "locked", "permission"]
    /// Seconds before the same error is logged again.
    private static let reportEvery: TimeInterval = 300

    private let store: TimelineStore
    private let sources: CaptureSources
    private let settings: @Sendable () -> RickSettings
    private let away: @Sendable () -> String?
    private var cadence: CaptureCadence
    /// The cadence the power profile wants now, read by `retune()`. Nil keeps the one given at creation.
    private let retuned: (@Sendable () -> CaptureCadence)?
    private let ownBundleID: String?
    /// Told when the grants are found lapsed (true) or restored (false), so the service can say so without polling the engine.
    private let onPermission: @Sendable (Bool) -> Void
    /// Told the address (redacted) of the window in front at each capture, nil when it has none, so the meeting detector can read it without a query.
    private let onFocus: @Sendable (String?) -> Void
    /// Handed each frame's redacted text once it is stored, for the stuck signal. Must not wait.
    private let onText: @Sendable (FrameObservation) -> Void

    private var debouncer: TriggerDebouncer
    private var open: [CGDirectDisplayID: OpenSegment] = [:]
    private var gap: (id: Int64, reason: String, start: Date, extended: Date)?
    private var lastCapture: [CGDirectDisplayID: Date] = [:]
    private var lastTick: Date
    private var lastProbe: (display: CGDirectDisplayID, signature: PixelSignature)?
    /// Seconds until the next tick: `probeInterval` after any trigger or visual change, doubling while probes find nothing. O(1) per tick.
    private(set) var probeWait: TimeInterval
    /// When the grants were last found held, nil when unknown or lapsed.
    private var grantsChecked: Date?
    private var permissionLapsed = false {
        didSet { if oldValue != permissionLapsed { onPermission(permissionLapsed) } }
    }
    private var lastReport: (message: String, time: Date)?
    private var capturing = false
    private var timer: Task<Void, Never>?
    /// The capture a fired trigger started. Unlike `timer` it survives a new trigger, and `run` waits for it before returning.
    private var flight: Task<Void, Never>?
    private var stopped = false
    /// Counts `closeAll`s, so a capture that spans one knows the segments it read are gone.
    private var generation = 0
    /// Open `suspend()` calls; capture stores nothing while any is open.
    private var suspensions = 0

    init(store: TimelineStore, sources: CaptureSources, settings: @escaping @Sendable () -> RickSettings, away: @escaping @Sendable () -> String?,
         cadence: CaptureCadence = .standard, ownBundleID: String? = Bundle.main.bundleIdentifier, onPermission: @escaping @Sendable (Bool) -> Void = { _ in },
         onFocus: @escaping @Sendable (String?) -> Void = { _ in }, onText: @escaping @Sendable (FrameObservation) -> Void = { _ in }, retuned: (@Sendable () -> CaptureCadence)? = nil) {
        self.store = store
        self.sources = sources
        self.settings = settings
        self.away = away
        self.cadence = cadence
        self.retuned = retuned
        self.ownBundleID = ownBundleID
        self.onPermission = onPermission
        self.onFocus = onFocus
        self.onText = onText
        debouncer = TriggerDebouncer(cadence: cadence)
        probeWait = cadence.probeInterval
        lastTick = sources.now()
    }

    // MARK: Lifecycle

    /// Captures until cancelled, then closes what is open. `pausedSince` is the start of a pause this run follows, recorded as a gap.
    func run(pausedSince: Date?) async {
        if let pausedSince { await writeGap("paused", from: pausedSince, to: sources.now()) }
        let (events, monitors) = await EventSources.start()
        grantsChecked = nil
        permissionLapsed = !grantsHeld(at: sources.now())
        stopped = false
        note(.start)
        RickLog.info("Time Travel capture started")
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await trigger in events { await self.note(trigger) } }
            group.addTask { await self.cadenceLoop() }
        }
        await monitors.stop()
        stopped = true
        timer?.cancel()
        if let flight { flight.cancel(); await flight.value }
        await Task { await self.closeAll(at: self.sources.now()) }.value
        RickLog.info("Time Travel capture stopped")
    }

    /// The settings changed: re-check the current window against the new exclusions.
    func settingsChanged() {
        note(.settings)
    }

    /// Waits out the capture under way, then ends every open segment and gap, so what the caller is about to delete is not written to again and no frame lands in it.
    /// Nothing is captured until each `suspend()` has its `resume()`.
    func suspend() async {
        suspensions += 1
        await flight?.value
        await closeAll(at: sources.now())
    }

    func resume() {
        suspensions -= 1
        if suspensions == 0 { note(.start) }
    }

    /// The power profile changed: takes the cadence it asks for from the next trigger and tick on. Reads the latest on every call, so calls may arrive in any order.
    func retune() {
        guard let retuned else { return }
        cadence = retuned()
        debouncer.cadence = cadence
        probeWait = cadence.probeInterval
    }

    // MARK: Triggers

    func note(_ trigger: CaptureTrigger) {
        if trigger != .idle { probeWait = cadence.probeInterval }
        debouncer.note(trigger, at: sources.now())
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        guard !stopped, let due = debouncer.due else { return }
        let delay = max(0, due.timeIntervalSince(sources.now()))
        timer = Task {
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { await fire() }
        }
    }

    /// Takes the due trigger, if any, and captures. A trigger that arrives mid-capture waits in the debouncer for the next round.
    func fire() async {
        guard !capturing, flight == nil else { return }
        let now = sources.now()
        let display = sources.frontApp().flatMap { sources.display($0.pid) }
        if let trigger = debouncer.take(at: now, lastCapture: display.flatMap { lastCapture[$0] }) {
            let task = Task { await capture(trigger) }
            flight = task
            await task.value
            flight = nil
        }
        schedule()
    }

    private func cadenceLoop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(probeWait)) } catch { return }
            await tick()
        }
    }

    /// Checks the machine state, then looks for a visual change and an idle stretch. Runs every `probeWait`.
    func tick() async {
        let now = sources.now()
        defer { lastTick = now }
        guard suspensions == 0 else { return }
        if now.timeIntervalSince(lastTick) > max(cadence.sleepHole, 2 * probeWait) {
            await closeAll(at: lastTick)
            await writeGap("locked", from: lastTick, to: now)
            note(.start)
            return
        }
        if let reason = blockedReason(polling: true) {
            await enterGap(reason, at: now)
            return
        }
        if let gap, Self.machineGaps.contains(gap.reason) { note(.start); return }
        guard let app = sources.frontApp(), let display = sources.display(app.pid) ?? sources.displays().first else { return }
        let s = settings()
        let gate = gate(s)
        if case .skip(let reason) = gate.checkApp(bundleID: app.bundleID, name: app.name) { await enterGap(reason, at: now); return }
        do {
            let signature = try await sources.probe(display, gate.hiddenApps, gate.hidesWindow, true)
            if let last = lastProbe, last.display == display, signature.fractionChanged(from: last.signature) >= cadence.probeThreshold { note(.probe) }
            else { probeWait = cadence.probeBackoff(from: probeWait) }
            lastProbe = (display, signature)
        } catch ScreenCaptureError.permission {
            grantsChecked = nil
        } catch {}
        if now.timeIntervalSince(lastCapture.values.max() ?? .distantPast) >= cadence.idleInterval { note(.idle) }
    }

    // MARK: Capture

    /// One capture of the focused display, plus any other display not seen for an idle interval when the trigger is the idle fallback.
    func capture(_ trigger: CaptureTrigger) async {
        guard !capturing else { return }
        capturing = true
        defer { capturing = false }
        let s = settings(), now = sources.now()
        guard s.timelineEnabled, suspensions == 0 else { return }
        if let reason = blockedReason(polling: false) { await enterGap(reason, at: now); return }
        guard let app = sources.frontApp() else { return }
        let gate = gate(s), redactor = Redactor(redactEmails: s.timelineRedactEmails)
        do {
            if case .skip(let reason) = gate.checkApp(bundleID: app.bundleID, name: app.name) { await enterGap(reason, at: now); return }
            guard let display = sources.display(app.pid) ?? sources.displays().first else { return }
            let read = await sources.read(app.pid)
            if let reason = blockedReason(polling: false) { await enterGap(reason, at: now); return }
            guard let read else { await enterGap("excluded", at: now); return }
            if case .skip(let reason) = gate.checkWindow(bundleID: app.bundleID, title: read.windowTitle, sensitivePane: read.sensitivePane) {
                await enterGap(reason, at: now)
                return
            }
            onFocus(read.url.flatMap(redactor.redact(url:)))
            try await record(display: display, trigger: trigger, app: app, title: read.windowTitle, url: read.url, ax: read.text, gate: gate, redactor: redactor, at: now)
            if trigger == .idle {
                for other in sources.displays() where other != display && now.timeIntervalSince(lastCapture[other] ?? .distantPast) >= cadence.idleInterval {
                    guard let window = sources.topWindow(other), gate.checkApp(bundleID: window.app.bundleID, name: window.app.name) == .allow,
                          gate.checkWindow(bundleID: window.app.bundleID, title: window.title, sensitivePane: false) == .allow else { continue }
                    try await record(display: other, trigger: trigger, app: window.app, title: window.title, url: nil, ax: "", gate: gate, redactor: redactor, at: now)
                }
            }
        } catch ScreenCaptureError.permission {
            permissionLapsed = true
            grantsChecked = nil
            report("Time Travel cannot capture: Screen Recording or Accessibility is not granted", at: now)
            await enterGap("permission", at: now)
        } catch ScreenCaptureError.windows {
            report("Time Travel cannot capture: the window list could not be read", at: now)
            await enterGap("excluded", at: now)
        } catch is CancellationError {
        } catch {
            report("Time Travel capture failed: \(error.localizedDescription)", at: now)
        }
    }

    /// Logs an error unless the same one was logged within `reportEvery`.
    private func report(_ message: String, at now: Date) {
        if let last = lastReport, last.message == message, now.timeIntervalSince(last.time) < Self.reportEvery { return }
        lastReport = (message, now)
        RickLog.error(message)
    }

    /// Stores one frame, unless the world changed while it was being taken: a pause, lock, disable, stop or `closeAll` since `epoch` drops it and its still.
    private func record(display: CGDirectDisplayID, trigger: CaptureTrigger, app: AppRef, title: String?, url: String?, ax: String, gate: PrivacyGate, redactor: Redactor, at now: Date) async throws {
        let epoch = generation
        guard !superseded(by: epoch) else { return }
        let relative = "\(TimelineStore.dayFolder(for: now))/\(TimelineStore.millis(now))-\(display).heic"
        guard let file = store.file(relative) else { return }
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(at: file) } }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let image = try await sources.still(display, gate.hiddenApps, gate.hidesWindow, cadence.maxEdge, cadence.stillQuality, file)
        guard !superseded(by: epoch) else { return }
        guard FileManager.default.fileExists(atPath: file.path) else {
            report("Time Travel skipped a frame: its still was not written", at: now)
            return
        }

        let key = SegmentKey(bundleID: app.bundleID, windowTitle: redactor.redact(title ?? ""), url: url.flatMap(redactor.redact(url:)), displayID: Int64(display))
        let current = open[display].flatMap { $0.key == key && now.timeIntervalSince($0.start) < cadence.segmentLimit ? $0 : nil }
        let signature = PixelSignature(image)
        if let signature, ProtectedVideo.isBlackedOut(signature, bundleID: app.bundleID, url: key.url) {
            lastCapture[display] = now
            await enterGap("excluded", at: now)
            return
        }
        var text = ax, source: NewFrame.TextSource = ax.isEmpty ? .none : .ax
        var unchanged = false, ocrDeferred = false
        if ax.count < cadence.thinText || cadence.ocrOnly.contains(app.bundleID.lowercased()) {
            if let signature, signature == current?.signature { unchanged = true }
            else if cadence.deferOCR { ocrDeferred = true }
            else {
                let ocr = await sources.ocr(image)
                if ocr.count > text.count { (text, source) = (ocr, .ocr) }
            }
        }
        guard !superseded(by: epoch) else { return }

        await leaveGap(at: now)
        var segment: OpenSegment
        if let current { segment = current }
        else {
            if let old = open[display] { await close(old, at: now) }
            let id = try await store.openSegment(NewSegment(bundleID: app.bundleID, appName: app.name, windowTitle: key.windowTitle, url: key.url, displayID: key.displayID, start: now))
            segment = OpenSegment(id: id, key: key, start: now)
            open[display] = segment
        }
        guard !superseded(by: epoch) else {
            if current == nil, open[display]?.id == segment.id { open[display] = nil; await close(segment, at: now) }
            return
        }
        let clean = unchanged ? "" : redactor.redact(text)
        let stored = unchanged ? nil : segment.text.add(clean)
        let frameSource = unchanged ? segment.source : source
        open[display] = segment
        let frameID = try await store.insertFrame(NewFrame(time: now, segmentID: segment.id, trigger: trigger.rawValue, text: stored, textSource: frameSource, width: image.width, height: image.height, still: relative))
        kept = true
        if !clean.isEmpty { onText(FrameObservation(segmentID: segment.id, frameID: frameID, bundleID: app.bundleID, appName: app.name, text: clean, time: now)) }
        if open[display]?.id == segment.id { open[display]?.signature = ocrDeferred ? nil : signature; open[display]?.source = frameSource }
        lastCapture[display] = now
    }

    /// Whether a capture begun at `epoch` may no longer store anything. Checked after every await that precedes a write.
    private func superseded(by epoch: Int) -> Bool {
        Task.isCancelled || epoch != generation || suspensions > 0 || !settings().timelineEnabled || blockedReason(polling: false) != nil
    }

    // MARK: Segments and gaps

    private func gate(_ s: RickSettings) -> PrivacyGate { PrivacyGate(excluded: s.timelineExcludedApps, sensitive: s.sensitiveApps, ownBundleID: ownBundleID) }

    /// Whether the grants are held, asking the system only when none was found held within `permissionTTL`. A lapse is never cached, so a restored grant shows on the next tick.
    private func grantsHeld(at now: Date) -> Bool {
        if let checked = grantsChecked, now.timeIntervalSince(checked) < cadence.permissionTTL { return true }
        let held = sources.hasPermissions()
        grantsChecked = held ? now : nil
        return held
    }

    /// Why nothing may be captured right now, as a gap reason. `polling` re-reads the grants (at most once per `permissionTTL`); triggers use the last poll.
    private func blockedReason(polling: Bool) -> String? {
        if settings().timelinePaused { return "paused" }
        if away() != nil { return "locked" }
        if polling { permissionLapsed = !grantsHeld(at: sources.now()) }
        return permissionLapsed ? "permission" : nil
    }

    private func close(_ segment: OpenSegment, at end: Date) async {
        let digest = segment.text.digest
        try? await store.closeSegment(segment.id, end: end, digest: digest)
        guard !digest.isEmpty, let embedder = store.embedder else { return }
        if let vector = await Task.detached(priority: .utility, operation: { embedder.unitVector(for: digest) }).value {
            try? await store.setVector(segmentID: segment.id, revision: embedder.revision, vector: vector)
        }
    }

    private func closeAll(at end: Date) async {
        let segments = open
        open = [:]
        generation += 1
        for segment in segments.values { await close(segment, at: end) }
        await leaveGap(at: end)
    }

    /// Ends open segments and starts, or keeps extending, a gap. The extension is written once per idle interval, not per tick.
    private func enterGap(_ reason: String, at now: Date) async {
        if let gap, gap.reason == reason, now.timeIntervalSince(gap.start) < cadence.segmentLimit {
            if now.timeIntervalSince(gap.extended) >= cadence.idleInterval, (try? await store.closeSegment(gap.id, end: now, digest: "")) != nil { self.gap?.extended = now }
            return
        }
        await closeAll(at: now)
        if let id = try? await store.openSegment(.gap(reason, start: now)) { gap = (id, reason, now, now) }
    }

    private func leaveGap(at now: Date) async {
        guard let ended = gap else { return }
        gap = nil
        try? await store.closeSegment(ended.id, end: now, digest: "")
    }

    /// A gap longer than `segmentLimit` is written as several, so no segment outgrows the bound `TimelineStore.segments(in:)` relies on.
    private func writeGap(_ reason: String, from start: Date, to end: Date) async {
        var from = start
        repeat {
            let to = min(end, from.addingTimeInterval(cadence.segmentLimit))
            guard let id = try? await store.openSegment(.gap(reason, start: from)) else { return }
            try? await store.closeSegment(id, end: to, digest: "")
            from = to
        } while from < end
    }
}
