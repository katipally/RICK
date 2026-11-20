import Foundation
import RHome

public enum SourcePermission: Sendable, Equatable {
    /// Full Disk Access, for the folders macOS keeps Messages, Mail and Safari in.
    case fullDisk, location, health
}

/// What the settings row shows for one source.
public enum SourceStatus: Sendable, Equatable {
    case off
    case needsPermission(SourcePermission)
    case indexing
    /// Indexed at least once; the date is when the last pass finished.
    case ready(Date?)
    /// Cannot work on this Mac or this build, with the reason in a sentence.
    case unavailable(String)
}

/// A person from Contacts, with every number and address, which is what merges a phone handle and an email handle into one entity.
public struct ContactCard: Sendable, Equatable {
    public var name: String
    public var phones: [String]
    public var emails: [String]
    public init(name: String, phones: [String] = [], emails: [String] = []) { self.name = name; self.phones = phones; self.emails = emails }
}

/// A calendar event or a meeting, reduced to what the graph learns from it.
public struct SourceMoment: Sendable, Equatable {
    public var title: String
    public var location: String
    public var start: Date
    public var end: Date
    public init(title: String, location: String = "", start: Date, end: Date) { self.title = title; self.location = location; self.start = start; self.end = end }
}

/// One thing the person sent, as the writing-style job reads it: the words of a text, or the subject line of a mail (Mail's index holds no bodies).
public struct WritingSample: Sendable, Equatable {
    public var origin: PersonalOrigin
    public var text: String
    public init(origin: PersonalOrigin, text: String) { self.origin = origin; self.text = text }
}

/// What the service reads that it does not own. Each answers empty when its permission is missing, so polling never raises a prompt.
public struct SourcesEnvironment: Sendable {
    /// The one contact a handle or a name belongs to, nil when none or several do.
    public var contact: @Sendable (String) async -> ContactCard? = { _ in nil }
    public var contactsAllowed: @Sendable () -> Bool = { false }
    public var events: @Sendable (_ from: Date, _ to: Date) async -> [SourceMoment] = { _, _ in [] }
    public var meetings: @Sendable (_ since: Date) async -> [SourceMoment] = { _ in [] }
    /// Whether the selected model runs off this Mac, or nil when none is selected or it cannot answer now. The writing-style job reads nothing without an answer.
    public var modelLeavesMac: @Sendable () async -> Bool? = { nil }
    /// Turns what the person sent into a note on how they write, with the selected model, and keeps it in memory. Does nothing when a note is already there.
    public var learnWritingStyle: @Sendable (_ samples: [WritingSample]) async throws -> Void = { _ in }
    public init() {}
}

enum Identifier {
    /// `mail:` for anything with an at sign, else `tel:` and the last ten digits, so "+1 (415) 555-0123" and "4155550123" are one key. Nil for text with neither.
    static func key(_ handle: String) -> String? {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") { return "mail:" + trimmed.lowercased() }
        let digits = trimmed.filter(\.isNumber)
        return digits.isEmpty ? nil : "tel:" + String(digits.suffix(10))
    }

    static func geo(latitude: Double, longitude: Double) -> String { String(format: "geo:%.3f,%.3f", latitude, longitude) }
    static func name(_ text: String, kind: String) -> String { kind + ":" + PersonalGraph.fold(text) }
}
