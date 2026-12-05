import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync
#if os(macOS)
import AppKit
#endif

/// Writes this device's `Presence` record (D6). It writes when something the phone shows has changed, and while a Mac holds itself awake it also writes a heartbeat every five minutes.
/// With nothing changed and no hold there is no timer and no write. The iPhone writes at most once every ten minutes, when it comes to the foreground.
@MainActor
public final class PresencePublisher {
    private struct Written: Equatable {
        var state: String
        var plugged: Bool?, holding: Bool, lowPower: Bool, lidHelper: Bool, stayReachable: Bool, lidAwake: Bool, lidWanted: Bool
        var holdRelease: HoldRelease?
        var holdReason: String?, holdUntil: Date?, learnedThrough: Date?
        var activeTask: String?
    }

    private static let macQuiet: TimeInterval = 240, phoneInterval: TimeInterval = 600, pruneInterval: TimeInterval = 86_400

    private let sync: any Syncing
    private let database: RickDatabase
    private let device: MacDeviceInfo
    private let platform: String
    private let power: @MainActor () -> PresenceInputs
    private var state = "active"
    private var last: (written: Written, at: Date)?
    private var lastPrune = Date.distantPast
    private var started = false
    private var tail: Task<SyncSendResult?, Never>?
    #if os(macOS)
    private var scheduler: NSBackgroundActivityScheduler?
    private var observers: [any NSObjectProtocol] = []
    #endif

    public init(sync: any Syncing, database: RickDatabase, device: MacDeviceInfo, platform: String, power: @escaping @MainActor () -> PresenceInputs) {
        self.sync = sync; self.database = database; self.device = device; self.platform = platform; self.power = power
    }

    public func start() {
        guard !started else { return }
        started = true
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { _ = self?.write("sleeping") } },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { _ = self?.write("active") } },
        ]
        #endif
        write("active")
    }

    /// Writes `quit` (a Mac) or `idle` (an iPhone) and stops watching.
    public func stop() {
        guard started else { return }
        write(platform == "mac" ? "quit" : "idle")
        started = false
        #if os(macOS)
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        scheduler?.invalidate()
        scheduler = nil
        #endif
    }

    /// Something presence shows may have changed: a power source, Low Power Mode, the awake hold, the active task, a setting, or the app coming to the foreground.
    public func changed() {
        guard started else { return }
        write(state == "sleeping" || state == "idle" ? "active" : nil)
        pruneIfDue()
    }

    #if os(macOS)
    private func heartbeat() { write(nil) }

    /// The one scheduler: it exists only while the Mac holds itself awake, because a Mac that is not holding may sleep and nothing would wake it for a write.
    private func follow(hold: Bool) {
        guard hold != (scheduler != nil) else { return }
        guard hold else {
            scheduler?.invalidate()
            scheduler = nil
            return
        }
        let beat = NSBackgroundActivityScheduler(identifier: "com.katipally.rick.presence")
        beat.interval = WorkLimits.heartbeatHolding
        beat.tolerance = 150
        beat.qualityOfService = .utility
        beat.repeats = true
        beat.schedule { [weak self] done in
            Task { @MainActor in self?.heartbeat() }
            done(.finished)
        }
        scheduler = beat
    }
    #endif

    /// Writes presence now, past the quiet period, and sends it at once. Nil while stopped.
    public func republish() async -> SyncSendResult? {
        guard started else { return nil }
        return await write(nil, flushing: true)?.value
    }

    @discardableResult
    private func write(_ newState: String?, flushing: Bool = false) -> Task<SyncSendResult?, Never>? {
        if let newState { state = newState }
        let inputs = power()
        #if os(macOS)
        if started { follow(hold: inputs.holding && state != "quit") }
        #endif
        let snapshot = Written(state: state, plugged: inputs.plugged, holding: inputs.holding, lowPower: inputs.lowPower, lidHelper: inputs.lidHelperReady, stayReachable: inputs.stayReachable,
                               lidAwake: inputs.lidAwake, lidWanted: inputs.lidWanted, holdRelease: inputs.holdRelease,
                               holdReason: inputs.holdReason.map { MacStepMapper.clip(Redaction.redact($0), WorkLimits.titleMax) }, holdUntil: inputs.holdUntil, learnedThrough: inputs.learnedThrough,
                               activeTask: inputs.activeTask.map { MacStepMapper.clip(Redaction.redact($0), WorkLimits.titleMax) })
        let stamp = Date.now
        let age = last.map { stamp.timeIntervalSince($0.at) } ?? .infinity
        if !flushing {
            if platform == "mac" { if last?.written == snapshot, age < Self.macQuiet { return nil } } else if age < Self.phoneInterval { return nil }
        }
        last = (snapshot, stamp)
        let (database, sync, device, platform, previous) = (database, sync, device, platform, tail)
        let task = Task {
            _ = await previous?.value
            return await Self.save(snapshot, at: stamp, database: database, sync: sync, device: device, platform: platform, flushing: flushing)
        }
        tail = task
        return task
    }

    private func pruneIfDue() {
        let stamp = Date.now
        guard platform == "mac", stamp.timeIntervalSince(lastPrune) > Self.pruneInterval else { return }
        lastPrune = stamp
        let (database, sync) = (database, sync)
        Task(priority: .utility) { await WorkPruning.run(database: database, sync: sync) }
    }

    private nonisolated static func save(_ presence: Written, at stamp: Date, database: RickDatabase, sync: any Syncing, device: MacDeviceInfo, platform: String, flushing: Bool) async -> SyncSendResult? {
        do {
            try await database.writer.mappedWrite { db in
                try db.execute(sql: """
                    INSERT OR REPLACE INTO presence (device, name, platform, state, plugged, holding, low_power, lid_helper, stay_reachable, lid_awake, lid_wanted, hold_release, active_task, heartbeat_at, app_version,
                                                     hold_reason, hold_until, learned_through)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [device.id, device.name, platform, presence.state, presence.plugged, presence.holding, presence.lowPower, presence.lidHelper, presence.stayReachable,
                                     presence.lidAwake, presence.lidWanted, presence.holdRelease?.rawValue, presence.activeTask, stamp, device.appVersion,
                                     presence.holdReason, presence.holdUntil, presence.learnedThrough])
            }
            let key = SyncKey(.presence, SyncName.presence(device: device.id))
            // A flush queues the record itself, and a second send from `enqueue` could win the race and leave the flush with nothing to report.
            if flushing { return await sync.flush([key])[key] }
            await sync.enqueue([key])
            return nil
        } catch {
            RickLog.error("This device's presence could not be saved: \(RickLog.kind(error), privacy: .public)")
            return .failed(RickLog.kind(error))
        }
    }
}
