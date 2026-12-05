import Foundation

/// The `phone` object in `settings.json`: what the owner's iPhone may do on this Mac, what reaches it, and when the owner counts as away. Missing keys take defaults.
public struct PhoneSettings: Codable, Sendable, Equatable {
    public static let suggestionsPerDayRange = 0...20
    public static let awayIdleMinutesRange = 0...120

    public var canView = true
    public var canControl = true
    public var canApprove = true
    public var sendQuestions = true
    public var sendApprovals = true
    public var sendSuggestions = true
    public var suggestionsPerDay = 3
    /// A finished task's summary.
    public var sendSummaries = true
    public var awayWhenLocked = true
    /// Minutes without input after which the owner counts as away; 0 turns the idle rule off.
    public var awayIdleMinutes = 10

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try c.fill(&canView, .canView)
        try c.fill(&canControl, .canControl)
        try c.fill(&canApprove, .canApprove)
        try c.fill(&sendQuestions, .sendQuestions)
        try c.fill(&sendApprovals, .sendApprovals)
        try c.fill(&sendSuggestions, .sendSuggestions)
        try c.fill(&suggestionsPerDay, .suggestionsPerDay)
        try c.fill(&sendSummaries, .sendSummaries)
        try c.fill(&awayWhenLocked, .awayWhenLocked)
        try c.fill(&awayIdleMinutes, .awayIdleMinutes)
        suggestionsPerDay = min(max(suggestionsPerDay, Self.suggestionsPerDayRange.lowerBound), Self.suggestionsPerDayRange.upperBound)
        awayIdleMinutes = min(max(awayIdleMinutes, Self.awayIdleMinutesRange.lowerBound), Self.awayIdleMinutesRange.upperBound)
    }

    private enum CodingKeys: String, CodingKey {
        case canView, canControl, canApprove, sendQuestions, sendApprovals, sendSuggestions, suggestionsPerDay, sendSummaries, awayWhenLocked, awayIdleMinutes
    }
}
