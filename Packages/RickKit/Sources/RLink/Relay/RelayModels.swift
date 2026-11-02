import CloudKit
import Foundation

/// What the Mac and the phone leave for each other in the person's private iCloud database. Fields a query needs stay plain;
/// everything that describes the person's work sits in `encryptedValues`, which Apple cannot read.
public enum Relay {
    public static let zoneName = "Rick"
    /// The container the iPhone app uses; the Mac derives its own from its bundle id, which is the same string in a release build.
    public static let containerID = "iCloud.com.rick.app"
    /// Records per CloudKit call. The service allows 400; smaller batches keep one failure cheap to retry.
    public static let batch = 100
}

/// A record the relay stores. `write` fills a record; `init?` reads one back and refuses what is not ours or is incomplete.
public protocol RelayModel: Sendable {
    static var recordType: String { get }
    var recordName: String { get }
    init?(_ record: CKRecord)
    func write(to record: CKRecord)
}

extension RelayModel {
    func record(in zone: CKRecordZone.ID) -> CKRecord {
        let record = CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: recordName, zoneID: zone))
        write(to: record)
        return record
    }
}

extension CKRecord {
    func plain<T: CKRecordValueProtocol>(_ key: String) -> T? { self[key] as? T }
    func secret<T: CKRecordValueProtocol>(_ key: String) -> T? { encryptedValues[key] }
    func uuid(_ key: String) -> UUID? { (self[key] as? String).flatMap(UUID.init(uuidString:)) }
}

/// The Mac's calling card. Its endpoints say where on a network the Mac is, so they are encrypted; the key is public by nature.
public struct RelayMac: RelayModel, Equatable {
    public static let recordType = "Mac"

    public enum Feature: String, CaseIterable, Sendable {
        /// The Mac answers a `RelayOffer`, so a phone can open a direct internet link to it.
        case punch
    }

    public static let allFeatures = Feature.allCases.map(\.rawValue)

    public var macID: UUID
    public var name: String
    public var publicKey: Data
    public var endpoints: [Endpoint]
    public var protocolVersion: Int
    /// By `Feature.rawValue`, so a name a newer Mac adds still decodes. Empty from a Mac that says nothing.
    public var features: [String]
    public var updatedAt: Date

    public init(macID: UUID, name: String, publicKey: Data, endpoints: [Endpoint], protocolVersion: Int = RLink.protocolVersion, features: [String] = allFeatures, updatedAt: Date = Date()) {
        (self.macID, self.name, self.publicKey, self.endpoints, self.protocolVersion, self.features, self.updatedAt) = (macID, name, publicKey, endpoints, protocolVersion, features, updatedAt)
    }

    public func offers(_ feature: Feature) -> Bool { features.contains(feature.rawValue) }

    public var recordName: String { macID.uuidString }

    public init?(_ record: CKRecord) {
        guard record.recordType == Self.recordType, let macID = UUID(uuidString: record.recordID.recordName), let publicKey: Data = record.plain("publicKey"),
              let version: Int = record.plain("protocolVersion"), let updatedAt: Date = record.plain("updatedAt"), let name: String = record.secret("name"),
              let json: Data = record.secret("endpoints"), let endpoints = try? LinkJSON.decode([Endpoint].self, from: json) else { return nil }
        self.init(macID: macID, name: name, publicKey: publicKey, endpoints: endpoints, protocolVersion: version, features: record.plain("features") ?? [], updatedAt: updatedAt)
    }

    public func write(to record: CKRecord) {
        record["publicKey"] = publicKey
        record["protocolVersion"] = protocolVersion
        record["features"] = features.isEmpty ? nil : features
        record["updatedAt"] = updatedAt
        record.encryptedValues["name"] = name
        record.encryptedValues["endpoints"] = (try? LinkJSON.encode(endpoints)) ?? Data()
    }
}

/// A phone asking to be trusted. Whoever can write to the person's private database is the person, so a Mac signed into the same account accepts it and says so in `ackedBy`.
public struct RelayDevice: RelayModel, Equatable {
    public static let recordType = "Device"
    public var deviceID: UUID
    public var name: String
    public var publicKey: Data
    public var platform: String
    public var createdAt: Date
    public var ackedBy: [UUID]

    public init(deviceID: UUID, name: String, publicKey: Data, platform: String, createdAt: Date = Date(), ackedBy: [UUID] = []) {
        (self.deviceID, self.name, self.publicKey, self.platform, self.createdAt, self.ackedBy) = (deviceID, name, publicKey, platform, createdAt, ackedBy)
    }

    public var recordName: String { deviceID.uuidString }

    public init?(_ record: CKRecord) {
        guard record.recordType == Self.recordType, let deviceID = UUID(uuidString: record.recordID.recordName), let publicKey: Data = record.plain("publicKey"),
              let platform: String = record.plain("platform"), let createdAt: Date = record.plain("createdAt"), let name: String = record.secret("name") else { return nil }
        let acks: [String] = record.plain("ackedBy") ?? []
        self.init(deviceID: deviceID, name: name, publicKey: publicKey, platform: platform, createdAt: createdAt, ackedBy: acks.compactMap(UUID.init(uuidString:)))
    }

    public func write(to record: CKRecord) {
        record["publicKey"] = publicKey
        record["platform"] = platform
        record["createdAt"] = createdAt
        // CloudKit refuses an empty list as the first value of a new field, so the field starts with the first acknowledgement.
        record["ackedBy"] = ackedBy.isEmpty ? nil : ackedBy.map(\.uuidString)
        record.encryptedValues["name"] = name
    }
}

/// A phone asking its Mac to meet it for a direct internet link: where the phone can be reached, under the nonce the whole attempt is bound to. One record per phone, so a retry replaces the earlier offer.
/// `info` is encrypted, since it says where the phone is; the ids and times stay plain so the Mac can tell whose it is and drop it when it is stale.
public struct RelayOffer: RelayModel, Equatable {
    public static let recordType = "Offer"
    public static let prefix = "offer."
    /// A punch window is seconds long, so an offer nobody took in a minute is no use.
    public static let lifetime: TimeInterval = 60

    public var macID: UUID
    public var deviceID: UUID
    public var info: PunchInfo
    public var createdAt: Date
    public var expiresAt: Date

    public init(macID: UUID, deviceID: UUID, info: PunchInfo, createdAt: Date = Date()) {
        (self.macID, self.deviceID, self.info, self.createdAt) = (macID, deviceID, info, createdAt)
        expiresAt = createdAt.addingTimeInterval(Self.lifetime)
    }

    public var recordName: String { Self.prefix + deviceID.uuidString }

    public init?(_ record: CKRecord) {
        guard record.recordType == Self.recordType, record.recordID.recordName.hasPrefix(Self.prefix), let macID = record.uuid("macID"), let deviceID = record.uuid("deviceID"),
              let createdAt: Date = record.plain("createdAt"), let expiresAt: Date = record.plain("expiresAt"), let json: Data = record.secret("punch"),
              let info = try? LinkJSON.decode(PunchInfo.self, from: json) else { return nil }
        self.init(macID: macID, deviceID: deviceID, info: info, createdAt: createdAt)
        self.expiresAt = expiresAt
    }

    public func write(to record: CKRecord) {
        record["macID"] = macID.uuidString
        record["deviceID"] = deviceID.uuidString
        record["createdAt"] = createdAt
        record["expiresAt"] = expiresAt
        record.encryptedValues["punch"] = (try? LinkJSON.encode(info)) ?? Data()
    }
}

/// The Mac's answer to a `RelayOffer`: where the Mac can be reached, with the offer's nonce echoed. Shaped like the offer, one record per phone.
public struct RelayAnswer: RelayModel, Equatable {
    public static let recordType = "Answer"
    public static let prefix = "answer."

    public var macID: UUID
    public var deviceID: UUID
    public var info: PunchInfo
    public var createdAt: Date
    public var expiresAt: Date

    public init(macID: UUID, deviceID: UUID, info: PunchInfo, createdAt: Date = Date()) {
        (self.macID, self.deviceID, self.info, self.createdAt) = (macID, deviceID, info, createdAt)
        expiresAt = createdAt.addingTimeInterval(RelayOffer.lifetime)
    }

    public var recordName: String { Self.prefix + deviceID.uuidString }

    public init?(_ record: CKRecord) {
        guard record.recordType == Self.recordType, record.recordID.recordName.hasPrefix(Self.prefix), let macID = record.uuid("macID"), let deviceID = record.uuid("deviceID"),
              let createdAt: Date = record.plain("createdAt"), let expiresAt: Date = record.plain("expiresAt"), let json: Data = record.secret("punch"),
              let info = try? LinkJSON.decode(PunchInfo.self, from: json) else { return nil }
        self.init(macID: macID, deviceID: deviceID, info: info, createdAt: createdAt)
        self.expiresAt = expiresAt
    }

    public func write(to record: CKRecord) {
        record["macID"] = macID.uuidString
        record["deviceID"] = deviceID.uuidString
        record["createdAt"] = createdAt
        record["expiresAt"] = expiresAt
        record.encryptedValues["punch"] = (try? LinkJSON.encode(info)) ?? Data()
    }
}

/// How Apple's push service reaches a phone, left for the Mac for when the phone has no live link to say it: a token that changed while the phone was away is still found. One record per phone, so the newest replaces the rest.
/// The tokens are encrypted; the times and flags stay plain. A phone from before the Live Activity tokens were left here writes only the alert token.
public struct RelayPush: RelayModel, Equatable {
    public static let recordType = "Push"
    public static let prefix = "push."

    public var deviceID: UUID
    public var alertToken: String
    /// The running Live Activity's update token; nil when none runs or from an older phone.
    public var liveActivityToken: String?
    public var startToken: String?
    public var sandbox: Bool
    /// Whether the phone lets the app show notifications; nil when it has not been asked.
    public var allowed: Bool?
    public var updatedAt: Date

    public init(deviceID: UUID, alertToken: String, liveActivityToken: String? = nil, startToken: String? = nil, sandbox: Bool, allowed: Bool?, updatedAt: Date = Date()) {
        (self.deviceID, self.alertToken, self.liveActivityToken, self.startToken, self.sandbox, self.allowed, self.updatedAt) = (deviceID, alertToken, liveActivityToken, startToken, sandbox, allowed, updatedAt)
    }

    public var recordName: String { Self.prefix + deviceID.uuidString }

    public init?(_ record: CKRecord) {
        guard record.recordType == Self.recordType, record.recordID.recordName.hasPrefix(Self.prefix), let deviceID = record.uuid("deviceID"), let updatedAt: Date = record.plain("updatedAt"),
              let sandbox: Int = record.plain("sandbox"), let alertToken: String = record.secret("alertToken") else { return nil }
        self.init(deviceID: deviceID, alertToken: alertToken, liveActivityToken: record.secret("liveActivityToken"), startToken: record.secret("startToken"), sandbox: sandbox != 0, allowed: record.plain("allowed").map { (value: Int) in value != 0 }, updatedAt: updatedAt)
    }

    public func write(to record: CKRecord) {
        record["deviceID"] = deviceID.uuidString
        record["updatedAt"] = updatedAt
        record["sandbox"] = sandbox ? 1 : 0
        record["allowed"] = allowed.map { $0 ? 1 : 0 }
        record.encryptedValues["alertToken"] = alertToken
        record.encryptedValues["liveActivityToken"] = liveActivityToken
        record.encryptedValues["startToken"] = startToken
    }
}

/// Any record of the relay, as read back.
public enum RelayItem: Sendable, Equatable {
    case mac(RelayMac), device(RelayDevice), offer(RelayOffer), answer(RelayAnswer), push(RelayPush)

    /// Record types an earlier version stored here. Nothing writes them now, so the Mac deletes what an account still holds.
    static let legacy: Set<String> = ["Up", "Down", "Approval", "Decision", "Alert"]

    init?(_ record: CKRecord) {
        if let value = RelayMac(record) { self = .mac(value) }
        else if let value = RelayDevice(record) { self = .device(value) }
        else if let value = RelayOffer(record) { self = .offer(value) }
        else if let value = RelayAnswer(record) { self = .answer(value) }
        else if let value = RelayPush(record) { self = .push(value) }
        else { return nil }
    }

    public var model: any RelayModel {
        switch self {
        case .mac(let value): value
        case .device(let value): value
        case .offer(let value): value
        case .answer(let value): value
        case .push(let value): value
        }
    }

    /// When a record that only lives for a while stops being worth keeping; nil for the ones that stay.
    public var expiresAt: Date? {
        switch self {
        case .offer(let value): value.expiresAt
        case .answer(let value): value.expiresAt
        case .mac, .device, .push: nil
        }
    }
}
