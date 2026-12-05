import Foundation
import REngineWire
import RHome
import RPower

/// Runs for as long as the person is logged in: holds the Mac awake for the reasons Rick.app sends and tells it how the hold stands. With no app linked its reasons lapse, so nothing is held.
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
    private var keepAppUp: Task<Void, Never>?
    /// When the app link last went down, or this process began, and again each time Rick is reopened so it gets a full grace to connect.
    private var downSince = Date.now
    private var reopens = 0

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
        let alwaysOn = flags.alwaysOn && appURL != nil
        hold.configure(reachable: flags.reachable, lid: flags.lid, alwaysOn: alwaysOn)
        guard alwaysOn != (keepAppUp != nil) else { return }
        keepAppUp?.cancel()
        keepAppUp = alwaysOn ? Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(HoldPolicy.grace))) != nil { self?.reopenAppIfGone() }
        } : nil
    }

    private var status: KeeperStatus {
        KeeperStatus(hold: hold.state, reason: hold.reason, lidAwake: hold.lidAwake, lidFailed: hold.lidFailed, batteryPercent: hold.snapshot.percent, onBattery: hold.snapshot.onBattery, lowPower: hold.snapshot.lowPower)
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
        if up { Task { await attach(linkGeneration) } } else { downSince = .now; hold.appGone() }
    }

    /// The Rick.app this keeper lives in, while it still exists. A deleted or moved app is never held awake for.
    private var appURL: URL? {
        guard let app = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
              app.pathExtension == "app", FileManager.default.fileExists(atPath: app.path) else { return nil }
        return app
    }

    /// With Always on, a Rick that quit or crashed comes back once its link has been down for `HoldPolicy.grace`. It opens in the background, so it takes no focus.
    /// After 3 reopens that never connected the wait doubles each time, up to 30 minutes, so a Rick that crashes on launch is not relaunched forever at full pace.
    private func reopenAppIfGone() {
        guard let app = appURL else { return applySettings() }
        let wait = min(1_800, HoldPolicy.grace * Double(1 << min(max(reopens - 2, 0), 5)))
        guard !linked, Date.now.timeIntervalSince(downSince) >= wait else { return }
        downSince = .now
        reopens += 1
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", app.path]
        do { try open.run() } catch { RickLog.error("Could not reopen Rick: \(error.localizedDescription)") }
    }

    private func attach(_ generation: Int) async {
        while linked, generation == linkGeneration {
            if case .attached(let epoch)? = try? await link.call(.attach(epoch: appEpoch, ackedSeq: lastSeqDone, status: status)) {
                guard generation == linkGeneration else { return }
                if epoch != appEpoch { appEpoch = epoch; lastSeqDone = 0 }
                attached = true
                reopens = 0
                lastReported = status
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: Pushes from the app

    private func handle(_ seq: UInt64, _ push: KeeperPush) async {
        if seq > lastSeqDone, case .reasons(let reasons) = push { hold.update(reasons) }
        if await link.done(seq: seq) { lastSeqDone = max(lastSeqDone, seq) }
    }
}
