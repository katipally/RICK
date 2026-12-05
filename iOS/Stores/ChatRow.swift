import Foundation
import RChat
import RCore
import RStore

/// One row of the transcript. A value the screen compares cheaply: `contentVersion` is the only input of a row that changes while it streams.
struct ChatRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case user, rick, system, macWork(TaskID), approval(String), approvalResolved(String), taskReport(TaskID) }
    enum Delivery: Equatable, Sendable { case sending, sent, delivered, failed(String) }
    struct Media: Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case image(file: String, width: Int?, height: Int?)
            /// `file` is empty for a file the person attached: only its text reached the message.
            case file(name: String, file: String, bytes: Int64?)
        }
        var source: Source
    }

    let id: String
    var kind: Kind
    /// Markdown source.
    var text = ""
    /// Non-nil when the reply has cards, images, a failure to show or block Markdown, which the plain bubble cannot draw.
    var reply: Reply?
    var media: [Media] = []
    var sentAt: Date
    var delivery: Delivery?
    var via: TurnChannel?
    /// Bumps only when `text`, `reply` or `media` changed.
    var contentVersion = 0
    /// The emoji each actor put on this message. A reaction change makes the row unequal, so it redraws.
    var reactions: MessageReactions = [:]
    /// The message a user message replied to, while that message still exists.
    var replyTo: ReplyQuote?
    /// The person's thumbs up or down on this reply.
    var rating: MessageRating?
    /// The short replies Rick suggested at the end of this answer, for chips under it. Empty when it suggested none.
    var quickReplies: [String] = []
    /// The reply used Rick's browser, which can put the browser card under it once the reply has something to draw.
    var browsed = false

    /// A reply that has nothing to draw yet or ended with nothing (a turn of tool calls only). The transcript would measure it at zero height on every layout pass, and the typing dots already stand in for it.
    var drawsNothing: Bool { kind == .rick && text.isEmpty && reply == nil && media.isEmpty && quickReplies.isEmpty && reactions.isEmpty && rating == nil }

    /// This row as the message a reply points at.
    var quote: ReplyQuote { ReplyQuote(id: id, role: kind == .user ? .user : .assistant, content: [.text(text)]) }

    /// Bytes this row holds, for the transcript's memory cap. O(parts).
    var cost: Int {
        reply?.parts.reduce(text.utf8.count) { total, part in if case .text(let text) = part { total + text.utf8.count } else { total } } ?? text.utf8.count
    }

    /// Sets the streamed reply and bumps `contentVersion` only when something the row shows changed. Once rich, a row stays rich.
    /// `scanned` is how far into the text the block Markdown check has read, so a plain reply is read once in all, not once per update.
    mutating func apply(_ streamed: Reply, scanned: inout Int) {
        let text = streamed.text
        let reply = reply != nil || Self.isRich(streamed, text: text, scanned: &scanned) ? streamed : nil
        let browsed = browsed || streamed.parts.contains(where: Self.isBrowse)
        guard text != self.text || reply != self.reply || browsed != self.browsed else { return }
        (self.text, self.reply, self.browsed) = (text, reply, browsed)
        contentVersion += 1
    }

    private static func isBrowse(_ part: ReplyPart) -> Bool { if case .tool(let step) = part { step.name == "browse" } else { false } }
}

extension ChatRow {
    /// The rows one stored message shows: normally one, and a card row after a reply that handed work to the Mac. O(size of the message).
    static func rows(from message: SessionManager.StoredMessage) -> [ChatRow] {
        switch message.role {
        case .user: user(message).map { [$0] } ?? []
        case .assistant: assistant(message)
        case .system: [ChatRow(id: message.id, kind: .system, text: text(of: message.content), sentAt: message.createdAt)]
        case .tool: []
        }
    }

    private static func user(_ message: SessionManager.StoredMessage) -> ChatRow? {
        var media: [Media] = []
        for block in message.content {
            switch block {
            case .image(let image): if let file = image.file { media.append(Media(source: .image(file: file, width: nil, height: nil))) }
            case .mention(let mention) where mention.kind == .file: media.append(Media(source: .file(name: mention.name, file: "", bytes: Int64(mention.text.utf8.count))))
            case .text(let text): if let attached = AttachedFile.split(text) { media.append(Media(source: .file(name: attached.name, file: "", bytes: Int64(attached.text.utf8.count)))) }
            default: break
            }
        }
        let words = text(of: message.content)
        guard !words.isEmpty || !media.isEmpty else { return nil }
        var row = ChatRow(id: message.id, kind: .user, text: words, media: media, sentAt: message.createdAt, delivery: message.via.map { TurnChannel(rawValue: $0) != nil } ?? true ? .delivered : nil, via: message.via.flatMap(TurnChannel.init(rawValue:)))
        (row.reactions, row.replyTo) = (message.reactions, message.replyTo)
        return row
    }

    private static func assistant(_ message: SessionManager.StoredMessage) -> [ChatRow] {
        if message.content.isTaskReport, case .tool(let step) = message.content[0] {
            let report = step.result.isEmpty ? step.argument : step.argument + "\n" + step.result
            return [ChatRow(id: message.id, kind: .taskReport(String(step.id.dropFirst(ToolStep.reportPrefix.count))), text: report, sentAt: message.createdAt)]
        }
        let reply = strippingReplay(message)
        var row = ChatRow(id: message.id, kind: .rick, text: reply.text, sentAt: message.createdAt)
        var scanned = 0
        if isRich(reply, text: row.text, scanned: &scanned) { row.reply = reply }
        (row.reactions, row.rating) = (message.reactions, message.rating)
        row.quickReplies = message.quickReplies
        var rows = [row]
        for block in message.content {
            switch block {
            case .image(let image): if let file = image.file { rows[0].media.append(Media(source: .image(file: file, width: nil, height: nil))) }
            case .tool(let step) where step.name == "browse": rows[0].browsed = true
            case .tool(let step) where step.name == "mac" && step.result.hasPrefix("task:") && !step.isTaskReport:
                let task = String(step.result.dropFirst("task:".count).prefix { !$0.isNewline })
                rows.append(ChatRow(id: "\(message.id).mac.\(task)", kind: .macWork(task), text: step.argument, sentAt: message.createdAt))
            default: break
            }
        }
        return rows
    }

    /// The words as typed: text blocks on their own lines, and a chip other than a file inline as its `@name`.
    private static func text(of blocks: [ContentBlock]) -> String {
        var words = ""
        var afterText = false
        for block in blocks {
            switch block {
            case .text(let text) where !text.hasPrefix(AttachedFile.marker):
                if afterText { words += "\n" }
                words += text
                afterText = true
            case .mention(let mention) where mention.kind != .file:
                words += "@" + mention.name
                afterText = false
            default: break
            }
        }
        return words
    }

    /// The replay is what the model was sent, a payload the screen never draws and a row would otherwise hold for as long as it is loaded.
    private static func strippingReplay(_ message: SessionManager.StoredMessage) -> Reply {
        let full = message.reply
        guard message.content.contains(where: { if case .replay = $0 { true } else { false } }) else { return full }
        return Reply(blocks: message.content.filter { if case .replay = $0 { false } else { true } }, end: full.end, provider: full.provider)
    }

    static func isRich(_ reply: Reply, text: String, scanned: inout Int) -> Bool {
        if case .failed = reply.end { return true }
        if case .unavailable = reply.end { return true }
        if !reply.thinking.isEmpty { return true }
        return reply.parts.contains { if case .widget = $0 { true } else if case .image = $0 { true } else { false } } || hasBlockMarkdown(text, from: &scanned)
    }

    /// A heading, list, quote, table row or code fence at the start of a line. Reads from the start of the line `scanned` points into, which the text only grows past, and leaves `scanned` at the start of its last line,
    /// since that line may still be growing into a marker. O(new text) for a text that grows by appending.
    private static func hasBlockMarkdown(_ text: String, from scanned: inout Int) -> Bool {
        let utf8 = text.utf8
        if scanned > utf8.count { scanned = 0 }
        let lines = text[utf8.index(utf8.startIndex, offsetBy: scanned)...].split(separator: "\n", omittingEmptySubsequences: false)
        defer { scanned = utf8.count - (lines.last?.utf8.count ?? 0) }
        return lines.contains { line in
            let line = line.drop { $0 == " " }
            if line.hasPrefix("#") || line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") || line.hasPrefix(">") || line.hasPrefix("|") || line.hasPrefix("```") { return true }
            let digits = line.prefix { $0.isASCII && $0.isNumber }
            return !digits.isEmpty && line.dropFirst(digits.count).hasPrefix(". ")
        }
    }
}
