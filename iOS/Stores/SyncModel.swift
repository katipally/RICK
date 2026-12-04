import Foundation
import RHome
import RLink
import RPhone
import RSync

@MainActor @Observable
final class SyncModel {
    /// What `checkMac` found: iCloud gave no answer in time, the account is fine, or it has a problem this phone cannot fix from here.
    enum MacCheck: Equatable { case unanswered, usable, blocked(SyncUnavailable) }

    /// `nil` until the first status arrives, so no screen claims anything about iCloud before it is known.
    private(set) var status: SyncStatus?
    private(set) var lastSynced: Date?

    @ObservationIgnored private var sync: (any Syncing)?
    @ObservationIgnored private var link: LinkClient?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var lastFetch: ContinuousClock.Instant?

    /// A fetch on every foreground would cost a CloudKit request each time the person glances at the phone.
    private static let activateGap = Duration.seconds(3)

    func attach(_ sync: any Syncing, link: LinkClient?) {
        self.sync = sync
        self.link = link
        guard let link else { return }
        link.onSync = { data in Task { await sync.receiveLinked(data) } }
        link.onReachable = { [weak link] up in
            guard up else { Task { await sync.setLink(send: nil) }; return }
            Task { await sync.setLink(send: { [weak link] data in
                guard let link else { return false }
                return (try? await link.send(LinkControl(kind: LinkControl.syncKind, body: data))) != nil
            }) }
        }
    }

    /// How this phone reaches its Mac right now, apart from iCloud: not at all, on the same network, or over the internet.
    var linkState: LinkState { link?.state ?? .offline }

    /// Whether iOS refused this app the local network, which is the one thing that keeps a direct link from ever starting.
    var localNetworkDenied: Bool { link?.localNetworkDenied ?? false }

    func startLink() { link?.start() }

    /// Which Mac to try for a direct link before one has been seen on this network: one that is awake, a Mac that stays reachable over one that may sleep, then the newest heartbeat. O(n).
    /// With none awake the link falls back to the Mac it last connected to.
    func preferMac(from macs: [MacPresenceView]) {
        let awake = macs.filter { if case .asleep = $0.state { false } else { $0.state != .notRunning } }
        link?.macAwake = macs.isEmpty ? nil : !awake.isEmpty
        link?.preferredMac = awake.max { ($0.stayReachable ? 1 : 0, $0.lastSeen) < ($1.stayReachable ? 1 : 0, $1.lastSeen) }?.id
    }

    /// `watching`: the screen viewer is open, which includes remote control. `busy`: a Mac task or request is live. Either one wants the direct link.
    func directLink(watching: Bool, busy: Bool) {
        link?.userWatching = watching
        link?.wantsDirect = watching || busy
    }

    func foregrounded(_ front: Bool) { link?.foregrounded(front) }

    /// Follows the status stream, which keeps only the newest value. Idle while nothing syncs.
    func start() {
        guard let sync, watcher == nil else { return }
        watcher = Task { [self] in
            for await next in sync.status {
                if next != status { status = next }
                if case .idle(let date?) = next, date != lastSynced { lastSynced = date }
            }
        }
    }

    /// A fetch can only do something while sync is on, online and idle.
    var canFetch: Bool {
        switch status {
        case .idle, .error: true
        case nil, .unavailable, .syncing, .offline: false
        }
    }

    /// Whether iCloud refuses sync outright, which no retry on this phone changes.
    var isUnavailable: Bool {
        if case .unavailable = status { true } else { false }
    }

    /// Asks iCloud for the Mac's presence now, then reads the account, so a Mac that is not there can be told apart from a phone that cannot reach iCloud.
    func checkMac() async -> MacCheck {
        let found = await withTimeout(.seconds(25)) { [self] () async -> SyncUnavailable? in
            await AppEnvironment.shared.republishPresence()
            await fetchNow()
            return await status == .unavailable(.disabled) ? .disabled : LiveSyncAccount().status()
        }
        guard let found else { return .unanswered }
        return found.map(MacCheck.blocked) ?? .usable
    }

    func fetchNow() async {
        lastFetch = .now
        await sync?.fetchNow(.user)
    }

    /// A fetch for the app's own reasons (launch, activation), skipped when one ran in the last 3 seconds.
    func fetch(_ reason: SyncFetchReason) async {
        if let lastFetch, lastFetch.duration(to: .now) < Self.activateGap { return }
        lastFetch = .now
        await sync?.fetchNow(reason)
    }
}
