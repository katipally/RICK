import RLink

struct VideoProfile: Equatable, Sendable {
    let longestSide: Int
    let fps: Double
    let bitrate: Int
}

extension VideoTier {
    var profile: VideoProfile {
        switch self {
        case .high: VideoProfile(longestSide: 1600, fps: 30, bitrate: 5_000_000)
        case .medium: VideoProfile(longestSide: 1280, fps: 20, bitrate: 2_500_000)
        case .low: VideoProfile(longestSide: 960, fps: 12, bitrate: 1_000_000)
        }
    }

    fileprivate var lower: VideoTier? {
        switch self {
        case .high: .medium
        case .medium: .low
        case .low: nil
        }
    }

    fileprivate var higher: VideoTier? {
        switch self {
        case .high: nil
        case .medium: .high
        case .low: .medium
        }
    }
}

/// Picks the video tier from one second of evidence at a time. Pressure is send drops (the link's and the encoder's together) above 2, or the phone reporting more than 2 dropped frames or
/// frames over 250 ms late. Two pressured seconds in a row step down; ten calm seconds step up; two changes are never closer than 5 seconds. The phone's decoded fps is left out on purpose:
/// a still screen sends nothing, so a low rate says nothing about the link. O(1) per call.
struct VideoGovernor: Sendable {
    static let pressuredSeconds = 2, calmSeconds = 10, gapSeconds = 5

    private(set) var tier: VideoTier
    private var pressured = 0, calm = 0
    private var sinceChange = Self.gapSeconds

    init(tier: VideoTier) { self.tier = tier }

    /// The new tier when this second changes it, else nil. `feedback` is the phone's latest report, nil when none arrived this second.
    mutating func decide(sendDrops: Int, feedback: VideoFeedback?) -> VideoTier? {
        let pressure = sendDrops > 2 || (feedback.map { $0.dropped > 2 || $0.lateMs > 250 } ?? false)
        pressured = pressure ? pressured + 1 : 0
        calm = pressure ? 0 : calm + 1
        sinceChange += 1
        guard sinceChange >= Self.gapSeconds,
              let next = pressured >= Self.pressuredSeconds ? tier.lower : (calm >= Self.calmSeconds ? tier.higher : nil) else { return nil }
        (tier, pressured, calm, sinceChange) = (next, 0, 0, 0)
        return next
    }
}
