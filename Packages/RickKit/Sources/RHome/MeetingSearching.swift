import Foundation

/// Who spoke: the person at this Mac (the microphone) or everyone else on the call (the system audio).
public enum MeetingChannel: String, Sendable, Codable, CaseIterable {
    case me, them

    public var label: String { self == .me ? "Me" : "Them" }
}

public enum MeetingState: String, Sendable, Codable {
    case recording, transcribing, summarizing, done, failed
}

/// One transcribed utterance. Times are milliseconds from the start of the meeting.
public struct MeetingLine: Sendable, Equatable {
    public let channel: MeetingChannel
    public let startMS: Int
    public let endMS: Int
    public let text: String

    public init(channel: MeetingChannel, startMS: Int, endMS: Int, text: String) {
        self.channel = channel
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
    }
}

public struct MeetingActionItem: Sendable, Equatable {
    public enum Status: String, Sendable { case open, reminderAdded = "reminder_added", dismissed }

    public let id: Int64
    public let text: String
    /// Who has to do it, when the transcript said.
    public let owner: MeetingChannel?
    /// ISO date, when the transcript named one.
    public let due: String?
    public let status: Status
    public let reminderID: String?

    public init(id: Int64, text: String, owner: MeetingChannel?, due: String?, status: Status, reminderID: String?) {
        self.id = id
        self.text = text
        self.owner = owner
        self.due = due
        self.status = status
        self.reminderID = reminderID
    }
}

/// A meeting that matched a search, with the transcript lines that matched best.
public struct MeetingHit: Sendable, Equatable {
    public let id: String
    public let title: String
    public let started: Date
    public let ended: Date?
    public let summary: String?
    /// Best matches first, empty when only the title or summary matched or the query was too short to rank.
    public let lines: [MeetingLine]

    public init(id: String, title: String, started: Date, ended: Date?, summary: String?, lines: [MeetingLine]) {
        self.id = id
        self.title = title
        self.started = started
        self.ended = ended
        self.summary = summary
        self.lines = lines
    }
}

/// A whole meeting: its card, transcript in time order, and action items.
public struct MeetingDetail: Sendable, Equatable {
    public let id: String
    public let title: String
    public let started: Date
    public let ended: Date?
    public let state: MeetingState
    public let summary: String?
    /// A fix-it or failure the card shows.
    public let note: String?
    public let lines: [MeetingLine]
    public let actionItems: [MeetingActionItem]

    public init(id: String, title: String, started: Date, ended: Date?, state: MeetingState, summary: String?, note: String?, lines: [MeetingLine], actionItems: [MeetingActionItem]) {
        self.id = id
        self.title = title
        self.started = started
        self.ended = ended
        self.state = state
        self.summary = summary
        self.note = note
        self.lines = lines
        self.actionItems = actionItems
    }
}

/// What the tools read of Meetings, so `RTools` never imports the database. `RMeetings.MeetingStore` is the implementation.
public protocol MeetingSearching: Sendable {
    /// Meetings whose lines, title or summary match, best first, at most `limit` (clamped to 1...20). A meeting is in range when its span overlaps `from...to`.
    /// A query of one or two characters matches words that start with it; an empty query lists the newest meetings.
    func search(_ query: String, from: Date?, to: Date?, limit: Int) async throws -> [MeetingHit]
    /// The meeting with this id, nil when it was deleted.
    func meeting(id: String) async throws -> MeetingDetail?
}

/// What the `meetings` tool changes, beside what it reads. `RMeetings.MeetingStore` is the implementation.
public protocol MeetingManaging: MeetingSearching {
    func setActionItem(id: Int64, status: MeetingActionItem.Status) async throws
    /// Removes the meeting with its transcript, summary and audio. Nothing brings it back.
    func delete(id: String) async throws
}
