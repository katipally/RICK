import Foundation

/// How much Rick may speak up. It sets a soft daily budget and the confidence a suggestion needs; urgent items ignore both.
public enum ProactiveVolume: String, Codable, Sendable, CaseIterable { case off, low, normal, high }

/// The `proactive` object in `settings.json`. Missing keys take defaults.
public struct ProactiveSettings: Codable, Sendable, Equatable {
    /// The master switch: off, Rick submits, shows, queues and notifies nothing of its own accord, and anything pending is cleared.
    public var enabled = true
    public var volume = ProactiveVolume.normal
    public var reminders = true
    public var promises = true
    public var followUps = true
    public var stuckHelper = true
    public var screenMemory = true
    public var brief = true
    public var morningBrief = true
    /// Minutes after midnight. The brief comes at the first unlock after this.
    public var morningBriefMinute = 6 * 60
    public var eveningBrief = true
    public var eveningBriefMinute = 18 * 60
    public var quietHours = false
    public var quietStartMinute = 22 * 60
    public var quietEndMinute = 8 * 60
    /// Stay quiet while a macOS Focus is on. Needs the person's yes to macOS's Focus question, asked when this is turned on.
    public var respectFocus = true

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&enabled, .enabled)
        if let raw = try c.decodeIfPresent(String.self, forKey: .volume), let parsed = ProactiveVolume(rawValue: raw) { volume = parsed }
        try c.fill(&reminders, .reminders)
        try c.fill(&promises, .promises)
        try c.fill(&followUps, .followUps)
        try c.fill(&stuckHelper, .stuckHelper)
        try c.fill(&screenMemory, .screenMemory)
        try c.fill(&brief, .brief)
        try c.fill(&morningBrief, .morningBrief)
        try c.fill(&morningBriefMinute, .morningBriefMinute)
        try c.fill(&eveningBrief, .eveningBrief)
        try c.fill(&eveningBriefMinute, .eveningBriefMinute)
        try c.fill(&quietHours, .quietHours)
        try c.fill(&quietStartMinute, .quietStartMinute)
        try c.fill(&quietEndMinute, .quietEndMinute)
        try c.fill(&respectFocus, .respectFocus)
        for path in [\ProactiveSettings.morningBriefMinute, \.eveningBriefMinute, \.quietStartMinute, \.quietEndMinute] { self[keyPath: path] = min(max(self[keyPath: path], 0), 1439) }
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, volume, reminders, promises, followUps, stuckHelper, screenMemory, brief, morningBrief, morningBriefMinute, eveningBrief, eveningBriefMinute, quietHours, quietStartMinute, quietEndMinute, respectFocus
    }

    /// Whether the person turned this kind's source on. Meetings and other follow their own switches elsewhere.
    public func allows(_ kind: Suggestion.Kind) -> Bool {
        switch kind {
        case .reminder: reminders
        case .promise: promises
        case .followUp: followUps
        case .stuck: stuckHelper
        case .memory: screenMemory
        case .brief: brief
        case .meeting, .other: true
        }
    }

    /// Whether `date` falls in the quiet hours, which may wrap past midnight. Equal start and end is no quiet time.
    public func isQuiet(at date: Date, calendar: Calendar) -> Bool {
        guard quietHours, quietStartMinute != quietEndMinute else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return quietStartMinute < quietEndMinute ? (quietStartMinute..<quietEndMinute).contains(minute) : minute >= quietStartMinute || minute < quietEndMinute
    }
}

private extension KeyedDecodingContainer {
    func fill<T: Decodable>(_ value: inout T, _ key: Key) throws {
        if let decoded = try decodeIfPresent(T.self, forKey: key) { value = decoded }
    }
}
