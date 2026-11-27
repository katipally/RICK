import Foundation

/// What a model off this Mac may read of one source. `ask` lets the tool read it and asks the person every time; `never` keeps it out.
public enum CloudAccess: String, Codable, Sendable, CaseIterable { case ask, allowed, never }

/// The `sources` object in `settings.json`. Every source is off until the person turns it on, and nothing here leaves this Mac unless the person allows it per source.
public struct SourcesSettings: Codable, Sendable, Equatable {
    /// `PersonalSource` raw values that are on.
    public var enabled: [String] = []
    /// The people, places and topics Rick links up from the sources that are on, Calendar and Meetings.
    public var graph = false
    /// Rick may offer a routine when the same app or site opens at the same time on most weekdays.
    public var habits = false
    /// Rick may read the person's sent Messages and Mail once and keep a short note on how they write, which drafts use. Off until the person turns it on.
    public var writingStyle = false
    /// Rows, people and places not seen for this many days are dropped, clamped to 7...730.
    public var retentionDays = 90
    /// Per origin (`PersonalOrigin` raw value): a missing entry means `ask`.
    public var cloud: [String: CloudAccess] = [:]

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&enabled, .enabled)
        try c.fill(&graph, .graph)
        try c.fill(&habits, .habits)
        try c.fill(&writingStyle, .writingStyle)
        try c.fill(&retentionDays, .retentionDays)
        retentionDays = min(max(retentionDays, 7), 730)
        try c.fill(&cloud, .cloud)
    }

    private enum CodingKeys: String, CodingKey { case enabled, graph, habits, writingStyle, retentionDays, cloud }

    public func isOn(_ source: PersonalSource) -> Bool { PersonalSource.offered.contains(source) && enabled.contains(source.rawValue) }
    public var anyOn: Bool { PersonalSource.offered.contains(where: isOn) }

    public mutating func set(_ source: PersonalSource, on: Bool) {
        enabled.removeAll { $0 == source.rawValue }
        if on { enabled.append(source.rawValue) }
    }

    public func access(_ origin: PersonalOrigin) -> CloudAccess { cloud[origin.rawValue] ?? .ask }

    /// The origins a read may use. On this Mac that is every source that is on and the three Rick already holds. When the turn can leave this Mac, `never` is out, and with
    /// `askedFirst` false `ask` is out too, which suits text put in a prompt without a question. Meetings never leave this Mac.
    public func readable(leavesMac: Bool, askedFirst: Bool) -> Set<PersonalOrigin> {
        Set(PersonalOrigin.allCases.filter { origin in
            guard let source = PersonalSource(rawValue: origin.rawValue) else { return !leavesMac || origin == .calendar }
            guard isOn(source) else { return false }
            guard leavesMac else { return true }
            switch access(origin) {
            case .allowed: return true
            case .ask: return askedFirst
            case .never: return false
            }
        })
    }
}
