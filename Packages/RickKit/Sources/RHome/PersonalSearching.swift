import Foundation

/// Where a fact about the person came from. The first five are indexed on this Mac only when the person turns them on; the rest are read from Rick's own stores.
public enum PersonalOrigin: String, Codable, Sendable, CaseIterable {
    case browser, messages, mail, location, health, calendar

    /// One bit per origin, so a stored entity can say every origin that taught Rick about it in one integer. Bits 64 and 128 are retired and must not be reused: stored masks may still carry them.
    public var bit: Int { 1 << (Self.allCases.firstIndex(of: self) ?? 0) }
    public static func mask(_ origins: some Sequence<PersonalOrigin>) -> Int { origins.reduce(0) { $0 | $1.bit } }
}

/// The sources the person switches on one by one, each with its own local index.
public enum PersonalSource: String, Codable, Sendable, CaseIterable, Identifiable {
    case browser, messages, mail, location, health
    public var id: String { rawValue }
    public var origin: PersonalOrigin { PersonalOrigin(rawValue: rawValue) ?? .browser }
    /// The sources the person and the model are shown. Health stays out because HealthKit gives a Mac app no data; its case stays so stored settings and masks keep their meaning.
    public static let offered = allCases.filter { $0 != .health }
}

public enum PersonalKind: String, Sendable, CaseIterable { case person, place, topic, habit, history }

public struct PersonalHit: Sendable, Equatable {
    public let kind: PersonalKind
    public let origin: PersonalOrigin?
    public let time: Date?
    public let title: String
    public let detail: String

    public init(kind: PersonalKind, origin: PersonalOrigin?, time: Date?, title: String, detail: String) {
        self.kind = kind; self.origin = origin; self.time = time; self.title = title; self.detail = detail
    }
}

/// What the `personal` tool and the per-turn people and places note read, so `RTools` never imports the indexes. `RSources.SourcesService` is the implementation.
public protocol PersonalSearching: Sendable {
    /// Hits from the `allowed` origins only, newest or best first, at most `limit`. `kinds` empty means every kind. An empty query lists the newest.
    func search(_ query: String, kinds: Set<PersonalKind>, allowed: Set<PersonalOrigin>, from: Date?, to: Date?, limit: Int) async throws -> [PersonalHit]
    /// A few lines about the known people and places named in `words`, at most `characters` long, or nil when none is named.
    func about(_ words: String, allowed: Set<PersonalOrigin>, characters: Int) async -> String?
}
