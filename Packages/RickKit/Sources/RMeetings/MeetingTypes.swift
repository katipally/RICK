import Foundation
import RHome

/// Why a meeting stopped recording. The raw value is what `meetings.stop_reason` holds.
public enum MeetingStopReason: String, Sendable {
    case manual, appReleased = "app_released", eventEnded = "event_ended", silence, quit, crash
}

/// What the card says went wrong or was approximated. `MeetingRecord.note` holds one of these codes, or `failed: <reason>` after a step failed.
public enum MeetingNote {
    /// Allowing Rick under System Settings > Privacy & Security > Screen & System Audio Recording fixes it; the Me channel still recorded.
    public static let systemAudioDenied = "system_audio_denied"
    /// The system channel stayed silent while the call app was playing sound, which is what a missing grant looks like.
    public static let systemAudioSilent = "system_audio_silent"
    /// The call app's audio was not found, so every app's sound except Rick's was recorded.
    public static let allSystemAudio = "all_system_audio"
    public static let noSpeech = "no_speech"
    public static let failedPrefix = "failed: "
}

/// A calendar event as the detector reads it. The app maps its own event type onto this.
public struct UpcomingEvent: Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    /// Where a meeting link usually sits.
    public var location: String
    public var notes: String

    public init(id: String, title: String, start: Date, end: Date, allDay: Bool = false, location: String = "", notes: String = "") {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.location = location
        self.notes = notes
    }
}

/// A call the detector believes is happening.
public struct MeetingCandidate: Sendable, Equatable {
    public enum Source: String, Sendable { case callApp, browser, calendar }

    public let source: Source
    public let appName: String
    /// The app holding the microphone; nil for a calendar-only candidate.
    public let bundleID: String?
    public let title: String
    public let eventID: String?
    public let eventEnd: Date?
}

public enum MeetingSignal: Sendable, Equatable {
    case started(MeetingCandidate)
    /// The tracked candidate is over (see `MeetingDetector.track`).
    case ended(MeetingStopReason)
}

/// "Record 'Standup'?" The app shows it with Record and Not now and answers through `MeetingService.accept` or `decline`.
public struct MeetingPrompt: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let candidate: MeetingCandidate
    public var title: String { candidate.title }
    public var appName: String { candidate.appName }
}

public enum MeetingRecordingState: Sendable, Equatable {
    case idle
    case recording(id: String, title: String, since: Date)
    /// Files are closed; the transcript, summary and offers are being made.
    case processing(id: String, title: String)
}

/// What the summarizer closure hands back for a transcript.
public struct MeetingSummary: Sendable, Equatable {
    public struct ActionItem: Sendable, Equatable {
        public var text: String
        public var owner: MeetingChannel?
        /// ISO date, when the transcript named one.
        public var due: String?

        public init(text: String, owner: MeetingChannel? = nil, due: String? = nil) {
            self.text = text
            self.owner = owner
            self.due = due
        }
    }

    /// A memory Rick could keep; it waits for the person's approval.
    public struct Fact: Sendable, Equatable {
        public var fact: String
        /// The transcript words the fact rests on.
        public var quote: String

        public init(fact: String, quote: String) {
            self.fact = fact
            self.quote = quote
        }
    }

    public var summary: String
    public var actionItems: [ActionItem]
    public var facts: [Fact]

    public init(summary: String, actionItems: [ActionItem] = [], facts: [Fact] = []) {
        self.summary = summary
        self.actionItems = actionItems
        self.facts = facts
    }
}

/// The header of a stored meeting.
public struct MeetingRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let bundleID: String?
    public let eventID: String?
    public let started: Date
    public let ended: Date?
    public let state: MeetingState
    public let stopReason: String?
    public let summary: String?
    public let note: String?
    /// `~/.rick/meetings/<id>`, holding `me.m4a`, `them.m4a` and their numbered successors.
    public let folder: URL
}

public struct NewMeeting: Sendable {
    public var title: String
    public var bundleID: String?
    public var eventID: String?
    public var started: Date

    public init(title: String, bundleID: String? = nil, eventID: String? = nil, started: Date = Date()) {
        self.title = title
        self.bundleID = bundleID
        self.eventID = eventID
        self.started = started
    }
}

/// One recorded file of a channel. A device switch starts the next one.
public struct MeetingAudioFile: Sendable, Equatable {
    public let channel: MeetingChannel
    /// Relative to the meeting folder: `me.m4a`, `me.2.m4a`, `them.m4a`.
    public let file: String
    public let offsetMS: Int
    public let device: String?
}

/// A memory offer waiting for approval.
public struct ProposedFact: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable { case proposed, saved, dismissed }

    public let id: Int64
    public let meetingID: String
    public let fact: String
    public let quote: String
    public let status: Status
}
