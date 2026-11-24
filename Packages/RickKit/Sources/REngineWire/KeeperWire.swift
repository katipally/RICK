import Foundation
import RTelegram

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
    /// One Telegram update, with the voice note or file the keeper already downloaded, or why it could not.
    case update(TelegramUpdate, voicePath: String?, filePath: String?, fileName: String?, downloadError: String?)
    case done(seq: UInt64, messageID: Int?, error: String?)
    case status(KeeperStatus)
}

public enum KeeperReply: Codable, Sendable, Equatable {
    /// `appOffset` is the next `getUpdates` offset the app saved, if it has one.
    case attached(epoch: String, appOffset: Int?)
    case accepted
    /// The app already handled this update.
    case duplicate
    case ok
}

/// App to keeper.
public enum KeeperPush: Codable, Sendable, Equatable {
    /// `wantsID`: report the sent message's id in `done`.
    case send(chat: Int64, text: String, buttons: [[ChatButton]]?, wantsID: Bool)
    case edit(chat: Int64, id: Int, text: String)
    case typing(chat: Int64)
    case photo(chat: Int64, path: String, mediaType: String)
    case answerCallback(id: String, text: String?)
    /// The bot token, or nil to forget it.
    case token(String?)
    /// Start the awake hold again, for another full stretch.
    case rearm
    /// Forget everything the keeper stores.
    case erase
}

public struct KeeperStatus: Codable, Sendable, Equatable {
    public enum Poll: String, Codable, Sendable, Equatable { case connected, offline, conflict, unauthorized, off }
    public enum Release: String, Codable, Sendable, Equatable { case battery, lowPower, timer, off }
    public enum Hold: Codable, Sendable, Equatable { case holding(since: Date?), released(Release) }

    public var poll: Poll
    public var hold: Hold
    public var lidAwake: Bool
    public var batteryPercent: Int?
    public var onBattery: Bool
    public var lowPower: Bool

    public init(poll: Poll, hold: Hold, lidAwake: Bool = false, batteryPercent: Int? = nil, onBattery: Bool = false, lowPower: Bool = false) {
        self.poll = poll; self.hold = hold; self.lidAwake = lidAwake; self.batteryPercent = batteryPercent; self.onBattery = onBattery; self.lowPower = lowPower
    }
}
