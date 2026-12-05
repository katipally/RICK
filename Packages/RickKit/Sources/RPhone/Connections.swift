import Foundation
import GRDB
import RHome
import RStore
import RSync

public enum ConnectionKind: String, Codable, Sendable { case mcp, skill }

/// One toggle the iPhone asked for.
public struct ConnectionChange: Sendable, Equatable {
    public let kind: ConnectionKind
    public let id: String
    public let enabled: Bool
    public init(kind: ConnectionKind, id: String, enabled: Bool) { self.kind = kind; self.id = id; self.enabled = enabled }
}

/// What a Mac shares of its Connections for the iPhone's "Your Mac" sheet. A server is its label, transport, host and state: never a command line, environment, header, token, OAuth field or the rest of a URL.
public struct ConnectionsSnapshot: Codable, Sendable, Equatable {
    public struct Server: Codable, Sendable, Equatable, Identifiable {
        public enum Status: String, Codable, Sendable { case ok, connecting, failed, needsSignIn, untested }
        public var id: String { name }
        public var name: String
        /// `stdio` or `http`.
        public var transport: String
        public var account: String?, host: String?
        public var enabled: Bool
        public var status: Status

        public init(name: String, transport: String, account: String? = nil, host: String? = nil, enabled: Bool, status: Status) {
            self.name = name; self.transport = transport; self.account = account; self.host = host; self.enabled = enabled; self.status = status
        }
    }

    public struct Skill: Codable, Sendable, Equatable, Identifiable {
        public struct Need: Codable, Sendable, Equatable {
            public enum State: String, Codable, Sendable { case connected, configured, missing, disabled, failed }
            public var server: String
            public var state: State
            public init(server: String, state: State) { self.server = server; self.state = state }
        }
        public var id: String { name }
        public var name: String, summary: String
        public var enabled: Bool
        public var needs: [Need]

        public init(name: String, summary: String, enabled: Bool, needs: [Need] = []) { self.name = name; self.summary = summary; self.enabled = enabled; self.needs = needs }
    }

    public var servers: [Server], skills: [Skill]
    public var appControl: Bool, safari: Bool
    public var updatedAt: Date

    public init(servers: [Server] = [], skills: [Skill] = [], appControl: Bool = true, safari: Bool = false, updatedAt: Date = .now) {
        self.servers = servers; self.skills = skills; self.appControl = appControl; self.safari = safari; self.updatedAt = updatedAt
    }
}

/// What the phone asked of a Mac's Connections, kept in `sync_state` until it is sent: the newest choice per item, keyed `mcp:<name>` or `skill:<name>`.
struct ConnectionsRequestDraft: Codable, Sendable, Equatable {
    struct Item: Codable, Sendable, Equatable {
        var enabled: Bool
        var at: Date
    }

    var items: [String: Item] = [:]

    static func stateKey(_ mac: String) -> String { "connreq." + mac }

    /// O(1).
    mutating func set(_ kind: ConnectionKind, _ id: String, enabled: Bool, at: Date) { items[kind.rawValue + ":" + id] = Item(enabled: enabled, at: at) }

    /// The later entry per key wins, so two choices for one item are one. O(a + b).
    func merged(with other: Self) -> Self { Self(items: items.merging(other.items) { $0.at >= $1.at ? $0 : $1 }) }

    /// The entries that still count at `now`. O(n).
    func fresh(at now: Date) -> Self { Self(items: items.filter { now.timeIntervalSince($0.value.at) <= WorkLimits.connectionRequestWindow }) }

    /// Entries newer than what `last` holds and still fresh, which are the ones to apply. An entry that is not, is skipped without being an error, so a request repeated by a refetch changes nothing. O(n).
    func changes(since last: Self, now: Date) -> [ConnectionChange] {
        fresh(at: now).items.compactMap { key, item in
            let parts = key.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let kind = ConnectionKind(rawValue: String(parts[0])), item.at > (last.items[key]?.at ?? .distantPast) else { return nil }
            return ConnectionChange(kind: kind, id: String(parts[1]), enabled: item.enabled)
        }
    }
}

/// Writes this Mac's `ConnectionsSnapshot` for the iPhone. Like the task projection, it writes only while an iPhone has been seen in the last 14 days, and only when what the iPhone shows changed.
/// `changed()` is called for every signal that may have moved a server, a skill, the disabled list, app control or Safari; the first of a burst starts one wait and a single write follows. There is no timer otherwise.
public actor ConnectionsPublisher: SyncChangeSink {
    private let sync: any Syncing
    private let database: RickDatabase
    private let device: String
    private let read: @Sendable () async -> ConnectionsSnapshot
    private let now: @Sendable () -> Date
    private var last: ConnectionsSnapshot?
    private var settling: Task<Void, Never>?

    public init(sync: any Syncing, database: RickDatabase, device: String, read: @escaping @Sendable () async -> ConnectionsSnapshot, now: @escaping @Sendable () -> Date = { .now }) {
        self.sync = sync; self.database = database; self.device = device; self.read = read; self.now = now
    }

    public func changed() {
        guard settling == nil else { return }
        settling = Task {
            try? await Task.sleep(for: WorkLimits.projectionSettle, tolerance: .milliseconds(200))
            guard !Task.isCancelled else { return }
            settling = nil
            await publish()
        }
    }

    public func stop() {
        settling?.cancel()
        settling = nil
    }

    /// An iPhone's presence arriving may be the first sign of one, which opens the gate.
    public func synced(_ keys: Set<SyncKey>) async {
        if keys.contains(where: { $0.type == .presence }) { changed() }
    }

    /// One read of the snapshot and one write when it differs from the last. The comparison ignores the time, so a repeat signal writes nothing.
    func publish() async {
        let stamp = now(), device = device
        let (phoneSeen, stored) = (try? await database.reader.read { db in
            (try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM presence WHERE platform = 'ios' AND heartbeat_at > ?)", arguments: [stamp.addingTimeInterval(-WorkLimits.projectionPresenceWindow)]) == true,
             try Data.fetchOne(db, sql: "SELECT payload FROM mac_connections WHERE device = ?", arguments: [device]))
        }) ?? (false, nil)
        guard phoneSeen else { return }
        var snapshot = await read()
        snapshot.updatedAt = stamp
        if var previous = last ?? stored.flatMap({ try? JSONDecoder().decode(ConnectionsSnapshot.self, from: $0) }) {
            previous.updatedAt = stamp
            if previous == snapshot { return }
        }
        do {
            let payload = try JSONEncoder().encode(snapshot)
            try await database.writer.mappedWrite { try $0.execute(sql: "INSERT OR REPLACE INTO mac_connections (device, payload) VALUES (?, ?)", arguments: [device, payload]) }
            last = snapshot
            await sync.enqueue([SyncKey(.connectionsSnapshot, SyncName.connectionsSnapshot(device: device))])
        } catch {
            RickLog.error("The Connections snapshot could not be saved: \(RickLog.kind(error), privacy: .public)")
        }
    }
}
