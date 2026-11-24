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
    public static let keychain = Keychain(service: "com.rick.telegram")
}

/// Whether the person is away from the Mac: the screen is locked, or nothing was touched for ten minutes with Rick's notch closed.
public enum TelegramPresence {
    public static let idleAfter: TimeInterval = 600
    public static func isAway(idle: TimeInterval, locked: Bool, notchOpen: Bool = false) -> Bool { locked || (idle > idleAfter && !notchOpen) }
}

/// Who may talk to Rick. Only the first private chat that writes during the pairing window, then only that person in that chat.
public enum TelegramPairing {
    /// How long "Send any message to the bot" stays open.
    public static let window: TimeInterval = 600

    public enum Verdict: Equatable, Sendable { case pair(user: TelegramUser, chat: Int64), owner, ignore }

    public static func judge(_ message: TelegramMessage, config: TelegramConfig, pairingEnds: Date?, now: Date = .now) -> Verdict {
        guard let from = message.from, message.chat.type == "private" else { return .ignore }
        if config.isPaired { return from.id == config.ownerID && message.chat.id == config.chatID ? .owner : .ignore }
        guard let pairingEnds, now < pairingEnds else { return .ignore }
        return .pair(user: from, chat: message.chat.id)
    }

    /// A button press from anyone but the owner in the owner's chat is ignored.
    public static func owns(_ callback: TelegramCallback, config: TelegramConfig) -> Bool {
        config.isPaired && callback.from.id == config.ownerID && callback.message?.chat.id == config.chatID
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
