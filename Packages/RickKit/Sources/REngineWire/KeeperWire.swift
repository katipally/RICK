import Foundation

/// What `rick-keeper` and Rick.app say to each other on the engine socket, one JSON frame per line.
/// Every key starts with `k`, so a line of this dialect never decodes as the engine's own `Frame`, and the other way round.
public enum KeeperFrame: Codable, Sendable, Equatable {
    /// The keeper's first line, and the app's answer to it.
    case kHello
    case kAck
    case kCall(id: UInt64, call: KeeperCall)
    case kReply(id: UInt64, reply: KeeperReply)
    case kFail(id: UInt64, message: String)
    /// `seq` counts the app's pushes. The keeper answers each with `KeeperCall.done`, and `attach` tells the app where to resume.
    case kPush(seq: UInt64, push: KeeperPush)

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public func line() throws -> Data { try Self.encoder.encode(self) + [0x0A] }
    public static func decode(_ line: Data) throws -> KeeperFrame { try decoder.decode(KeeperFrame.self, from: line) }
}

/// Keeper to app.
public enum KeeperCall: Codable, Sendable, Equatable {
    /// `epoch` names the app run the keeper last talked to, so a restarted app is told apart from a reconnect. `ackedSeq` is the last push the keeper finished.
    case attach(epoch: String?, ackedSeq: UInt64, status: KeeperStatus)
    case done(seq: UInt64, error: String?)
    case status(KeeperStatus)
}

public enum KeeperReply: Codable, Sendable, Equatable {
    case attached(epoch: String)
    case ok
}

/// One thing Rick is doing that needs the Mac awake, and when it stops needing it. Every reason ends: the keeper drops it at `until` whatever the app does.
/// The keeper makes the `alwaysOn` reason itself from the setting, with no end; the other cutoffs still apply to it.
public struct HoldReason: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case task, phone, scheduled, manual, alwaysOn }
    public var id: String
    public var kind: Kind
    /// What the person reads, such as a task's title.
    public var label: String
    public var until: Date

    public init(id: String, kind: Kind, label: String, until: Date) { self.id = id; self.kind = kind; self.label = label; self.until = until }
}

/// App to keeper.
public enum KeeperPush: Codable, Sendable, Equatable {
    /// Every reason the app has now. It replaces the set before, so sending it again changes nothing.
    case reasons([HoldReason])
}

public struct KeeperStatus: Codable, Sendable, Equatable {
    /// `idle` is no live reason; the rest are cutoffs: low battery, heat (serious drops only a closed lid), critical heat, a closed lid on battery past its cap or without a task,
    /// another app turning sleep back on, and the 24 hour ceiling.
    public enum Release: String, Codable, Sendable, Equatable { case battery, thermal, critical, lidOnBattery, conflict, ceiling, idle }
    public enum Hold: Codable, Sendable, Equatable { case holding(since: Date?), released(Release) }

    public var hold: Hold
    /// The live reason that lasts longest, while holding.
    public var reason: HoldReason?
    /// True only while the root helper has confirmed the closed-lid lease.
    public var lidAwake: Bool
    /// The hold is up and the lid lease was wanted, but the helper did not confirm it.
    public var lidFailed: Bool
    public var batteryPercent: Int?
    public var onBattery: Bool
    public var lowPower: Bool

    public init(hold: Hold, reason: HoldReason? = nil, lidAwake: Bool = false, lidFailed: Bool = false, batteryPercent: Int? = nil, onBattery: Bool = false, lowPower: Bool = false) {
        self.hold = hold; self.reason = reason; self.lidAwake = lidAwake; self.lidFailed = lidFailed; self.batteryPercent = batteryPercent; self.onBattery = onBattery; self.lowPower = lowPower
    }
}
