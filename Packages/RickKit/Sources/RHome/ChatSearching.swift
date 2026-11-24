import Foundation

/// A past conversation that matched a search, with its first matching message.
public struct ChatHit: Sendable, Equatable {
    /// Names the conversation and the matching message, for `ChatSearching.excerpt`.
    public let id: String
    public let title: String
    public let started: Date
    public let messages: Int
    /// Matched words sit between U+0001 and U+0002.
    public let snippet: String

    public init(id: String, title: String, started: Date, messages: Int, snippet: String) {
        self.id = id; self.title = title; self.started = started; self.messages = messages; self.snippet = snippet
    }
}

public struct ChatSearchPage: Sendable, Equatable {
    public let hits: [ChatHit]
    public let more: Bool

    public init(hits: [ChatHit], more: Bool) { self.hits = hits; self.more = more }
}

/// A few messages around a match, oldest first.
public struct ChatExcerpt: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public let fromUser: Bool
        public let text: String
        public let isMatch: Bool

        public init(fromUser: Bool, text: String, isMatch: Bool) { self.fromUser = fromUser; self.text = text; self.isMatch = isMatch }
    }

    public let title: String
    public let started: Date
    public let lines: [Line]

    public init(title: String, started: Date, lines: [Line]) { self.title = title; self.started = started; self.lines = lines }
}

/// What `chat_search` reads of the conversation history, so `RTools` never imports the database. `RStore.SessionManager` is the implementation.
public protocol ChatSearching: Sendable {
    /// Conversations holding every word of `query` (the last may be a prefix), newest first, that were active within `from...to`.
    /// `viewing` names the conversation the person is in, which counts only through what its fold has shortened, since the rest is in view already.
    /// Skips `offset` conversations and returns at most `limit`.
    func search(_ query: String, from: Date?, to: Date?, viewing: String?, limit: Int, offset: Int) async throws -> ChatSearchPage
    /// The messages within `radius` of the one a hit's `id` names. Nil when that conversation is gone or malformed.
    func excerpt(of id: String, radius: Int) async throws -> ChatExcerpt?
}
