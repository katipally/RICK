import Foundation
import REngineWire
import RHome
import RPower

/// Runs for as long as the person is logged in: holds the Mac awake for the iPhone and tells Rick.app how the hold stands.
@MainActor final class Keeper {
    private static let settingsFallback = 60.0

    private let store = KeeperStore()
    private let hold = AwakeHold()
    private let pushes: AsyncStream<(UInt64, KeeperPush)>
    private let pushIn: AsyncStream<(UInt64, KeeperPush)>.Continuation
    private lazy var link = KeeperClient(
        path: store.socketPath,
        onPush: { [pushIn] seq, push in pushIn.yield((seq, push)) },
        onLink: { [weak self] up in Task { @MainActor in self?.linkChanged(up) } })

    private var linked = false
    private var attached = false
    private var linkGeneration = 0
    private var appEpoch: String?
    private var lastSeqDone: UInt64 = 0
    private var lastReported: KeeperStatus?
    private var settingsWatcher: FileWatcher?
    private var settingsSeen: Date?

    init() { (pushes, pushIn) = AsyncStream.makeStream() }

    func start() {
        hold.onChange = { [weak self] in self?.report() }
        hold.start()
        Task { for await (seq, push) in pushes { await handle(seq, push) } }
        Task { await link.start() }
        watchSettings()
    }

    func shutdown() async {
        Task { try? await Task.sleep(for: .seconds(3)); exit(0) }
        await hold.shutdown()
        exit(0)
    }

    // MARK: Settings and status

    private func watchSettings() {
        settingsWatcher = FileWatcher(url: store.settingsURL, fallback: Self.settingsFallback) { [weak self] in Task { @MainActor in self?.settingsChanged() } }
        settingsChanged()
    }

    private func settingsChanged() {
        guard store.settingsStamp != settingsSeen else { return }
        settingsSeen = store.settingsStamp
        applySettings()
    }

    private func applySettings() {
        let flags = store.flags()
        hold.configure(armed: flags.phone && flags.reachable, lid: flags.lid)
    }

    private var status: KeeperStatus {
        KeeperStatus(hold: hold.state, lidAwake: hold.lidAwake, lidFailed: hold.lidFailed, batteryPercent: hold.snapshot.percent, onBattery: hold.snapshot.onBattery, lowPower: hold.snapshot.lowPower)
    }

    private func report() {
        let current = status
        guard attached, current != lastReported else { return }
        lastReported = current
        Task { if (try? await link.call(.status(current))) == nil { lastReported = nil } }
    }

    // MARK: The app's socket

    private func linkChanged(_ up: Bool) {
        linked = up
        attached = false
        linkGeneration += 1
        if up { Task { await attach(linkGeneration) } }
    }

    private func attach(_ generation: Int) async {
        while linked, generation == linkGeneration {
            if case .attached(let epoch)? = try? await link.call(.attach(epoch: appEpoch, ackedSeq: lastSeqDone, status: status)) {
                guard generation == linkGeneration else { return }
                if epoch != appEpoch { appEpoch = epoch; lastSeqDone = 0 }
                attached = true
                lastReported = status
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: Pushes from the app

    private func handle(_ seq: UInt64, _ push: KeeperPush) async {
        if seq > lastSeqDone, case .rearm = push { hold.rearm() }
        if await link.done(seq: seq) { lastSeqDone = max(lastSeqDone, seq) }
    }
}
