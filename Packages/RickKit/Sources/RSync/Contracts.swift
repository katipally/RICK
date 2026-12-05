import CloudKit
import Foundation
import GRDB

public enum SyncZone: String, CaseIterable, Sendable {
    case chat, memory, config, work
    public static let containerID = "iCloud.com.katipally.rick"
    public var id: CKRecordZone.ID { CKRecordZone.ID(zoneName: "rick-\(rawValue)", ownerName: CKCurrentUserDefaultName) }
}

public enum SyncType: String, CaseIterable, Sendable {
    case segment = "Segment", message = "Message"
    case memoryItem = "MemoryItem"
    case settings = "Settings", agenda = "Agenda"
    case bookmark = "Bookmark", historyEntry = "HistoryEntry", cookieSet = "CookieSet"
    case presence = "Presence", macPreference = "MacPreference", lease = "Lease", macTask = "MacTask", macStep = "MacStep"
    case approvalPrompt = "ApprovalPrompt", approvalDecision = "ApprovalDecision", notice = "Notice"
    case connectionsSnapshot = "ConnectionsSnapshot", connectionsRequest = "ConnectionsRequest"

    public var zone: SyncZone {
        switch self {
        case .segment, .message: .chat
        case .memoryItem: .memory
        case .settings, .agenda, .bookmark, .historyEntry, .cookieSet: .config
        case .presence, .macPreference, .lease, .macTask, .macStep, .approvalPrompt, .approvalDecision, .notice, .connectionsSnapshot, .connectionsRequest: .work
        }
    }

    /// Bypasses the debounce and is sent with `sendChanges` at once.
    public var isPriority: Bool {
        switch self {
        case .lease, .macPreference, .approvalDecision, .macTask, .presence, .connectionsRequest: true
        default: false
        }
    }
}

public struct SyncKey: Hashable, Sendable {
    public let type: SyncType
    public let name: String

    public init(_ type: SyncType, _ name: String) { self.type = type; self.name = name }

    public init?(recordID: CKRecord.ID) {
        let name = recordID.recordName
        guard let type = SyncName.type(named: name) else { return nil }
        self.init(type, name)
    }

    public var recordID: CKRecord.ID { CKRecord.ID(recordName: name, zoneID: type.zone.id) }
}

/// recordName builders. The prefix is the only place a type is inferred from a name.
public enum SyncName {
    public static func segment(_ id: String) -> String { "seg-" + id }
    public static func message(_ id: String) -> String { "msg-" + id }
    /// `kind` is the fact's kind: a lesson is `lesson-`, the profile is exactly `profile`, anything else is `mem-`.
    public static func memory(_ id: String, kind: String) -> String {
        switch kind {
        case "profile": "profile"
        case "lesson": "lesson-" + id
        default: "mem-" + id
        }
    }
    public static let settings = "settings"
    public static func agenda(_ id: String) -> String { "agenda-" + id }
    public static func bookmark(_ id: String) -> String { "bm-" + id }
    public static func historyEntry(_ id: String) -> String { "hist-" + id }
    public static func cookieSet(_ id: String) -> String { "cks-" + id }
    public static func presence(device: String) -> String { "presence-" + device }
    public static func macPreference(device: String) -> String { "macpref-" + device }
    public static func lease(segment: String) -> String { "lease-" + segment }
    public static func task(_ id: String) -> String { "task-" + id }
    public static func step(task: String, n: Int) -> String { "step-\(task)-\(n)" }
    public static func approval(_ id: String) -> String { "appr-" + id }
    public static func decision(_ id: String) -> String { "decision-" + id }
    public static func notice(_ id: String) -> String { "notice-" + id }
    public static func connectionsSnapshot(device: String) -> String { "connsnap-" + device }
    public static func connectionsRequest(device: String) -> String { "connreq-" + device }
    /// A blob lives in the default zone and is not an engine record, so no `SyncType` owns this prefix.
    public static func blob(file: String) -> String { "att-" + file }

    /// Every name a type can have: a name starting with the prefix, or equal to it when `exact`.
    package static let table: [(prefix: String, exact: Bool, type: SyncType)] = [
        ("seg-", false, .segment), ("msg-", false, .message),
        ("mem-", false, .memoryItem), ("lesson-", false, .memoryItem), ("profile", true, .memoryItem),
        ("settings", true, .settings), ("agenda-", false, .agenda),
        ("bm-", false, .bookmark), ("hist-", false, .historyEntry), ("cks-", false, .cookieSet),
        ("presence-", false, .presence), ("macpref-", false, .macPreference), ("lease-", false, .lease),
        ("task-", false, .macTask), ("step-", false, .macStep),
        ("appr-", false, .approvalPrompt), ("decision-", false, .approvalDecision), ("notice-", false, .notice),
        ("connsnap-", false, .connectionsSnapshot), ("connreq-", false, .connectionsRequest)
    ]

    /// O(table size), at most 20 comparisons.
    package static func type(named name: String) -> SyncType? {
        table.first { $0.exact ? name == $0.prefix : name.hasPrefix($0.prefix) }?.type
    }
}

public enum EncodeOutcome: Sendable { case send, wait, gone }
public enum ApplyOutcome: Sendable, Equatable { case applied(touched: Set<String>), ignored }

/// One per record type. All methods run inside the coordinator's GRDB transaction on a background queue: no main-actor work, no network.
public protocol RecordCodec: Sendable {
    var type: SyncType { get }
    /// Fills `record` from the current local state. `.gone` turns the key into a delete, `.wait` leaves it queued (a streaming message, a child whose parent is not sent yet).
    func encode(_ key: SyncKey, into record: CKRecord, in db: Database) throws -> EncodeOutcome
    /// The same, for a record that goes to the connected peer instead of iCloud. A codec whose record waits on a parent reaching iCloud does not wait here, since the peer takes the parent first.
    func encode(_ key: SyncKey, into record: CKRecord, in db: Database, link: Bool) throws -> EncodeOutcome
    /// Writes a fetched record into local tables or files. Returns the local ids it touched (segment ids for messages) so derived columns can be recomputed.
    func apply(_ record: CKRecord, in db: Database) throws -> ApplyOutcome
    func remove(_ key: SyncKey, in db: Database) throws
    /// Resolves `serverRecordChanged`: returns the record to re-send, built on `server` (so it carries the server change tag).
    func merge(local: CKRecord, server: CKRecord) -> CKRecord
}

public extension RecordCodec {
    func encode(_ key: SyncKey, into record: CKRecord, in db: Database, link: Bool) throws -> EncodeOutcome { try encode(key, into: record, in: db) }
}

public protocol SyncChangeSink: Sendable {
    /// Called after an apply transaction commits, with every key it touched, in batches. Runs on the coordinator; hop yourself.
    func synced(_ keys: Set<SyncKey>) async
}

public enum SyncFetchReason: Sendable { case launch, activate, push, poll, user }
public enum SyncSendResult: Sendable, Equatable { case saved, conflict, failed(String) }
public enum SyncUnavailable: Sendable, Equatable { case noAccount, restricted, couldNotDetermine, temporarilyUnavailable, disabled }
public enum SyncStatus: Sendable, Equatable {
    case unavailable(SyncUnavailable)
    case idle(lastSynced: Date?)
    case syncing
    case offline
    case error(String)
}

public protocol Syncing: Sendable {
    func start() async
    func stop() async
    func fetchNow(_ reason: SyncFetchReason) async
    func enqueue(_ keys: [SyncKey]) async
    /// Sends exactly these records now (bypassing the debounce) and returns one result per key. Used for leases, claims and decisions.
    func flush(_ keys: [SyncKey]) async -> [SyncKey: SyncSendResult]
    func addSink(_ sink: any SyncChangeSink) async
    /// Newest-wins stream (`bufferingNewest(1)`).
    var status: AsyncStream<SyncStatus> { get }
    func eraseRemote() async throws
    /// Turns the direct link to the other device on with a sender for batches of records, or off with nil. A conformer with no link ignores it.
    func setLink(send: (@Sendable (Data) async -> Bool)?) async
    /// Applies records the other device sent over the direct link.
    func receiveLinked(_ payload: Data) async
    /// Writes the engine state held in memory to disk. The engine state is saved on a short timer, so an app going to the background calls this to lose none of it.
    func saveState() async
}

public extension Syncing {
    func setLink(send: (@Sendable (Data) async -> Bool)?) async {}
    func receiveLinked(_ payload: Data) async {}
    func saveState() async {}
}

public struct SyncOptions: Sendable {
    public var debounce = Duration.seconds(2)
    public var maxWait = Duration.seconds(10)
    /// How long a chat edit waits for others to ride along before it is sent on its own; the person is watching another device for it.
    public var chatDebounce = Duration.milliseconds(250)
    public var batchRecords = 100
    public var batchBytes = 2_000_000
    /// The longest the newest engine state waits in memory before it is written.
    public var stateInterval = Duration.milliseconds(1500)
    public var applyRecords = 200
    public var applyBytes = 4_000_000
    public init() {}
}

public protocol SyncAccountProviding: Sendable {
    func status() async -> SyncUnavailable?          // nil means ready
    func userRecordName() async throws -> String
    var changes: AsyncStream<Void> { get }
}

public protocol ThreadLeasing: Sendable {
    func acquire(segment: String) async throws -> ThreadLease
    func renew(_ lease: ThreadLease) async throws -> ThreadLease
    func release(_ lease: ThreadLease) async
}
public struct ThreadLease: Sendable, Equatable {
    public let segment: String, token: String, expiresAt: Date
    public init(segment: String, token: String, expiresAt: Date) { self.segment = segment; self.token = token; self.expiresAt = expiresAt }
}
public enum ThreadLeaseError: Error, Equatable, LocalizedError { case heldElsewhere(deviceName: String), needsICloud }

public struct AttachmentThumb: Sendable, Equatable {
    public let jpeg: Data, width: Int, height: Int, bytes: Int64
    public init(jpeg: Data, width: Int, height: Int, bytes: Int64) { self.jpeg = jpeg; self.width = width; self.height = height; self.bytes = bytes }
}
public protocol AttachmentFetching: Sendable {
    /// Returns the local file, downloading it into `attachments/` first when it is not there. Never loads the file into memory.
    func ensure(file: String, progress: (@Sendable (Double) -> Void)?) async throws -> URL
    /// Metadata plus the thumbnail only (CKFetchRecordsOperation with desiredKeys), cached in `sync_blob`.
    func thumbnail(file: String) async -> AttachmentThumb?
}
