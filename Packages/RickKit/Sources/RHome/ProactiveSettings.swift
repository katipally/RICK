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
    public var sideChats = true
    /// Updates from something the person asked Rick to watch.
    public var watching = true
    /// Mail, Messages and Calendar: a reply that is owed, a meeting to prepare for, two meetings that overlap. Reads only what the person turned on under Sources.
    public var attention = true
    public var quietHours = false
    public var quietStartMinute = 22 * 60
    public var quietEndMinute = 8 * 60
    /// Stay quiet while a macOS Focus is on. Needs the person's yes to macOS's Focus question, asked when this is turned on.
    public var respectFocus = true

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&enabled, .enabled)
        c.fillRaw(&volume, .volume)
        try c.fill(&reminders, .reminders)
        try c.fill(&promises, .promises)
        try c.fill(&followUps, .followUps)
        try c.fill(&sideChats, .sideChats)
        try c.fill(&watching, .watching)
        try c.fill(&attention, .attention)
        try c.fill(&quietHours, .quietHours)
        try c.fill(&quietStartMinute, .quietStartMinute)
        try c.fill(&quietEndMinute, .quietEndMinute)
        try c.fill(&respectFocus, .respectFocus)
        for path in [\ProactiveSettings.quietStartMinute, \.quietEndMinute] { self[keyPath: path] = min(max(self[keyPath: path], 0), 1439) }
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, volume, reminders, promises, followUps, sideChats, watching, attention, quietHours, quietStartMinute, quietEndMinute, respectFocus
    }

    /// Whether the person turned this kind's source on. Memory and other follow their own switches elsewhere.
    public func allows(_ kind: Suggestion.Kind) -> Bool {
        switch kind {
        case .reminder: reminders
        case .promise: promises
        case .followUp: followUps
        case .sideChat: sideChats
        case .watch: watching
        case .attention: attention
        case .memory, .other: true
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
