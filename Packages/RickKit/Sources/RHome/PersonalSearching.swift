import Foundation

/// Where a fact about the person came from. The first five are indexed on this Mac only when the person turns them on; the rest are read from Rick's own stores.
public enum PersonalOrigin: String, Codable, Sendable, CaseIterable {
    case browser, messages, mail, location, health, calendar, meetings

    /// One bit per origin, so a stored entity can say every origin that taught Rick about it in one integer. Bit 64 is retired and must not be reused: stored masks may still carry it.
    public var bit: Int { self == .meetings ? 128 : 1 << (Self.allCases.firstIndex(of: self) ?? 0) }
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
    /// A short string that differs when what `origin` holds for `query` (every row when nil) has changed, for a routine's quiet check. Never prompts: a source that is off answers `unavailable`.
    func changeToken(origin: PersonalOrigin, query: String?) async -> PersonalChange
    /// The new items of Mail or Messages since the state `token` a change check returned, for `query` when given, newest first, one per line, at most `characters` long. Nil when there are none or it cannot say.
    func newItems(origin: PersonalOrigin, query: String?, since token: String?, characters: Int) async -> String?
}

extension PersonalSearching {
    public func changeToken(origin: PersonalOrigin, query: String?) async -> PersonalChange { .unavailable("This source cannot be watched.") }
    public func newItems(origin: PersonalOrigin, query: String?, since token: String?, characters: Int) async -> String? { nil }
}

public enum PersonalChange: Sendable, Equatable {
    case token(String)
    /// The source cannot be read now, with the reason in a sentence.
    case unavailable(String)
}
