import Foundation
import RHome

/// What `~/.rick/telegram.json` keeps. The bot token is in the Keychain and never here.
public struct TelegramConfig: Codable, Equatable, Sendable {
    public var botUsername: String?
    public var ownerID: Int64?
    public var chatID: Int64?
    public var ownerName: String?
    /// The next `getUpdates` offset: every update below it was handled.
    public var offset: Int?
    /// Conversations a phone message started or continued, newest last, so a task they began reports back to the phone.
    public var conversations: [String] = []
    /// The day (yyyy-MM-dd) of `nudges`, and how many proactive nudges went to the phone that day.
    public var nudgeDay: String?
    public var nudges = 0
    public init() {}

    public static let conversationLimit = 50
    public static let nudgesPerDay = 3

    public mutating func remember(conversation id: String) {
        conversations.removeAll { $0 == id }
        conversations.append(id)
        if conversations.count > Self.conversationLimit { conversations.removeFirst(conversations.count - Self.conversationLimit) }
    }

    /// Counts one nudge for `day` and says whether it may go: three a day.
    public mutating func allowNudge(on day: String) -> Bool {
        if nudgeDay != day { (nudgeDay, nudges) = (day, 0) }
        guard nudges < Self.nudgesPerDay else { return false }
        nudges += 1
        return true
    }

    public var isPaired: Bool { ownerID != nil && chatID != nil }
    public static let tokenAccount = "telegram-bot-token"
    public static let keychain = Keychain(service: "com.katipally.rick.telegram")
}

/// Whether the person is away from the Mac: the screen is locked, or nothing was touched for ten minutes with Rick's notch closed.
public enum TelegramPresence {
    public static let idleAfter: TimeInterval = 600
    public static func isAway(idle: TimeInterval, locked: Bool, notchOpen: Bool = false) -> Bool { locked || (idle > idleAfter && !notchOpen) }
}

/// Who may talk to Rick. The Mac shows a one-time code; the first private message that carries it names a candidate, and only a click on the Mac
/// makes that account, in that chat, the owner. Then only the owner is heard. Nothing is ever said to a sender who has not offered the right code.
public struct TelegramPairing: Equatable, Sendable {
    /// How long a code stays good.
    public static let window: TimeInterval = 600
    public static let codeLength = 6
    /// Wrong codes from anyone before the code is burned. Six digits and five tries leave a guesser one chance in 200,000 per code.
    public static let maxWrong = 5

    public enum Ending: Equatable, Sendable { case expired, tooManyWrong, declined }
    public enum Phase: Equatable, Sendable {
        case off
        case waiting(code: String, until: Date)
        case confirming(TelegramUser, chat: Int64)
        case ended(Ending)
    }
    public enum Verdict: Equatable, Sendable { case owner, candidate, ignore }

    public private(set) var phase = Phase.off
    public private(set) var wrong = 0
    private var ends = Date.distantPast
    public init() {}

    /// When the code, or the account waiting for the person to confirm it, expires; nil when nothing is pending. An unanswered confirmation is not left open forever.
    public var deadline: Date? {
        switch phase {
        case .waiting, .confirming: ends
        case .off, .ended: nil
        }
    }

    /// A fresh code from the system's cryptographic generator, replacing any earlier one.
    public mutating func begin(now: Date) {
        let code = (0..<Self.codeLength).map { _ in String(Int.random(in: 0...9)) }.joined()
        ends = now.addingTimeInterval(Self.window)
        (phase, wrong) = (.waiting(code: code, until: ends), 0)
    }

    public mutating func cancel() { phase = .off }

    public mutating func decline() {
        if case .confirming = phase { phase = .ended(.declined) }
    }

    public mutating func expire(now: Date) {
        if deadline.map({ now >= $0 }) == true { phase = .ended(.expired) }
    }

    public mutating func judge(_ message: TelegramMessage, config: TelegramConfig, now: Date = .now) -> Verdict {
        guard let from = message.from, message.chat.type == "private" else { return .ignore }
        if config.isPaired { return from.id == config.ownerID && message.chat.id == config.chatID ? .owner : .ignore }
        expire(now: now)
        guard case .waiting(let code, _) = phase, let offered = Self.offered(message.text ?? "") else { return .ignore }
        if offered == code {
            phase = .confirming(from, chat: message.chat.id)
            ends = now.addingTimeInterval(Self.window)
            return .candidate
        }
        wrong += 1
        if wrong >= Self.maxWrong { phase = .ended(.tooManyWrong) }
        return .ignore
    }

    /// The code a message offers: its text, or the argument of the `/start` a t.me link sends, with spaces removed. One message is one try,
    /// so a text full of codes is a single wrong guess. Nil when nothing is offered, so tapping Start alone costs no try.
    static func offered(_ text: String) -> String? {
        var words = text.split(whereSeparator: \.isWhitespace)
        if let first = words.first, first == "/start" || first.hasPrefix("/start@") { words.removeFirst() }
        let joined = words.joined()
        return joined.isEmpty ? nil : joined
    }

    /// A button press from anyone but the owner in the owner's chat is ignored.
    public static func owns(_ callback: TelegramCallback, config: TelegramConfig) -> Bool {
        config.isPaired && callback.from.id == config.ownerID && callback.message?.chat.id == config.chatID
    }
}

extension TelegramUpdate {
    /// Whether the message, or the pressed button, came from `owner` in `chat`.
    public func isFrom(owner: Int64, chat: Int64) -> Bool {
        if let message { return message.from?.id == owner && message.chat.id == chat }
        return callbackQuery.map { $0.from.id == owner && $0.message?.chat.id == chat } ?? false
    }
}

/// How the keeper names a file from the phone and checks a path the app hands it, here so tests can reach them.
public enum TelegramFiles {
    /// The last part of a name Telegram supplied, so it cannot leave its folder; "file" when nothing usable is left.
    public static func stagedName(_ name: String) -> String {
        let clean = (name as NSString).lastPathComponent
        return ["", ".", "..", "/"].contains(clean) ? "file" : clean
    }

    /// Whether `path`, with `.` and `..` resolved, is inside `folder`.
    public static func isInside(_ path: String, folder: URL) -> Bool {
        URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/")
    }
}

/// How a reply is cut for the phone.
public enum TelegramText {
    /// Telegram refuses more than 4096; the slack is for the part count and anything counted differently.
    public static let limit = 4000
    public static let maxMessages = 6
    public static let overflow = "(full reply on your Mac)"
    /// A message older than this when it is handled, such as one that waited out a sleep, is held for a "go" and not run.
    public static let staleAfter: TimeInterval = 900

    public static func isStale(_ message: TelegramMessage, now: Date = .now) -> Bool { now.timeIntervalSince1970 - Double(message.date) > staleAfter }

    /// At most `maxMessages` pieces, each under `limit`, cut at a paragraph, else a line, else a space. The last one says the rest is on the Mac when the reply did not fit. O(length).
    public static func chunks(_ reply: String) -> [String] {
        var rest = Substring(reply.trimmingCharacters(in: .whitespacesAndNewlines))
        var pieces: [String] = []
        while !rest.isEmpty {
            let last = pieces.count == maxMessages - 1
            let room = last ? limit - overflow.utf16.count - 2 : limit
            let (head, tail) = cut(rest, room: room)
            pieces.append(tail.isEmpty ? String(head) : last ? String(head).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + overflow : String(head).trimmingCharacters(in: .whitespacesAndNewlines))
            if last { break }
            rest = Substring(tail.drop { $0.isWhitespace })
        }
        return pieces
    }

    private static func cut(_ text: Substring, room: Int) -> (head: Substring, tail: Substring) {
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text[end].utf16.count
            if used + next > room { break }
            used += next
            end = text.index(after: end)
        }
        guard end < text.endIndex else { return (text, "") }
        let window = text[..<end]
        for separator in ["\n\n", "\n", " "] {
            if let found = window.range(of: separator, options: .backwards), window.distance(from: window.startIndex, to: found.lowerBound) > window.count / 2 { return (text[..<found.lowerBound], text[found.upperBound...]) }
        }
        return (window, text[end...])
    }
}
