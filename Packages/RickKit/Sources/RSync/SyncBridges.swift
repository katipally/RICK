import Foundation
import RHome
import RStore

public enum SyncCodecs {
    /// The codecs of the chat, memory and config zones. The work codecs (`WorkCodecs.all`) belong to the phone protocol and are appended by the caller that builds the coordinator.
    public static func all(database: RickDatabase, home: RickHome, settings: ConfigFile<RickSettings>, memory: MemoryStore,
                           onScheduleChanged: @escaping @Sendable () async -> Void,
                           onRunRequested: @escaping @Sendable (_ routineID: String) async -> Void,
                           onProposal: @escaping @Sendable (_ routineID: String) async -> Void = { _ in },
                           cookies: CookieHooks = .none) -> [any RecordCodec] {
        [SegmentCodec(), MessageCodec(), MemoryItemCodec(root: home.root, memory: memory), SettingsCodec(database: database, settings: settings),
         RoutineCodec(database: database, onScheduleChanged: onScheduleChanged, onRunRequested: onRunRequested, onProposal: onProposal), RoutineRunCodec(), GoalCodec(),
         BookmarkCodec(), HistoryCodec(), CookieSetCodec(database: database, hooks: cookies)]
    }

    /// The codecs that finish an apply after it commits (a settings file write, a memory index refresh, a schedule change). The caller registers each with `Syncing.addSink`.
    public static func sinks(of codecs: [any RecordCodec]) -> [any SyncChangeSink] { codecs.compactMap { $0 as? any SyncChangeSink } }
}

/// Turns edits to the file-backed stores into outbox rows, without changing those stores. A fact or lesson the store saves, rewrites, archives or forgets reaches
/// `SyncFileScan.check` through `MemoryStore.whenChanged`; a settings edit, made in Rick or in the file, reaches `SettingsSync.captureEdits` through `ConfigFile.changes()`.
/// `activate` runs the full scan and the settings diff for edits made while the app was not looking. Nothing here repeats on a timer.
public actor SyncBridges {
    private let file: ConfigFile<RickSettings>
    private let scan: SyncFileScan
    private let settings: SettingsSync
    private let memory: MemoryStore
    private let lessons: MemoryStore?
    private var started = false
    private var changed = Set<String>()
    private var draining = false
    private var lastScan: ContinuousClock.Instant?

    /// `lessons` is the second `MemoryStore`, over `memory/lessons`. Without it lesson edits are found by the next full scan instead of when they happen.
    public init(database: RickDatabase, home: RickHome, settings: ConfigFile<RickSettings>, memory: MemoryStore, lessons: MemoryStore? = nil) {
        file = settings
        scan = SyncFileScan(database: database, root: home.root)
        self.settings = SettingsSync(database: database, settings: settings)
        self.memory = memory
        self.lessons = lessons
    }

    /// Subscribes to the stores and runs the first scan. Safe to call twice.
    public func start() async {
        guard !started else { return }
        started = true
        await memory.whenChanged { [weak self] id in Task { await self?.noted(id == MemoryStore.profileID ? MemoryFiles.profile : SyncName.memory(id, kind: "fact")) } }
        await lessons?.whenChanged { [weak self] id in Task { await self?.noted(SyncName.memory(id, kind: "lesson")) } }
        let (file, settings) = (file, settings)
        Task {
            let edits = await MainActor.run { file.changes() }
            for await _ in edits { await settings.captureEdits() }
        }
        await refresh(force: true)
    }

    /// The app became active. Skipped when the last scan is under a minute old or Low Power Mode is on; staged settings from iCloud are always written.
    public func activate() async { await refresh(force: false) }

    private func refresh(force: Bool) async {
        await settings.drainPending()
        if !force {
            guard !ProcessInfo.processInfo.isLowPowerModeEnabled, lastScan.map({ ContinuousClock.now - $0 >= .seconds(60) }) ?? true else { return }
        }
        lastScan = .now
        await settings.captureEdits()
        await scan.run()
    }

    /// Edits that pile up while one check runs are checked together; the loop ends when none are left.
    private func noted(_ name: String) {
        changed.insert(name)
        guard !draining else { return }
        draining = true
        Task { await flush() }
    }

    private func flush() async {
        while !changed.isEmpty {
            let names = changed
            changed = []
            await scan.check(names)
        }
        draining = false
    }
}
