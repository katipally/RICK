import Foundation

/// Every interval and threshold of the capture loop, in one place so a power profile can swap the set.
struct CaptureCadence: Sendable, Equatable {
    var debounce: TimeInterval = 0.2
    /// A soft trigger is dropped when the display was captured more recently than this.
    var softFloor: TimeInterval = 1.5
    var typingPause: TimeInterval = 0.7
    var scrollStop: TimeInterval = 0.4
    var probeInterval: TimeInterval = 3
    /// Share of the 32 by 32 grid that must move for a probe to count as a visual change.
    var probeThreshold = 0.05
    /// Seconds a granted Screen Recording and Accessibility check is trusted before the next tick asks again. A capture refused for a missing grant ends it early.
    var permissionTTL: TimeInterval = 20
    var idleInterval: TimeInterval = 30
    /// Longest side of a stored still.
    var maxEdge = 1920
    /// HEIC lossy quality of a stored still, 0 to 1.
    var stillQuality = 0.6
    /// A hot Mac skips OCR; the frame keeps its AX text and the next capture reads it again once it cools.
    var deferOCR = false
    /// AX text shorter than this is topped up with OCR.
    var thinText = 100
    /// A tick this much later than due means the Mac slept, so the time between is a gap.
    var sleepHole: TimeInterval = 20
    /// Longest a segment or gap lasts before the next one takes over. It bounds how far back `TimelineStore.segments(in:)` looks for one that reaches into a range.
    var segmentLimit: TimeInterval = 3600
    var compactEvery: TimeInterval = 300
    var compactAge: TimeInterval = 600
    var retentionEvery: TimeInterval = 3 * 3600
    var backfillBatch = 50
    /// Longest `TimelineService.stop()` waits for a stuck capture or encode to wind down.
    var stopLimit: TimeInterval = 2
    /// Stills turned into chunks per compaction run, so a long backlog is worked off in slices.
    var compactBatch = 600
    /// Seconds to rest between compaction slices, so a hot Mac gets room to cool.
    var compactRest: TimeInterval = 0
    /// Bits per second per pixel of a chunk. Screens barely change between frames, so this is generous for text.
    var bitsPerPixel = 0.5
    var bitrateRange = 500_000...8_000_000
    /// Apps whose text AX does not expose, so OCR always runs.
    var ocrOnly: Set<String> = ["com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable", "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "com.figma.desktop", "com.bohemiancoding.sketch3"]

    /// The wait after a probe that found nothing new: doubled, up to half an idle interval so the idle capture is never skipped for landing a hair early.
    func probeBackoff(from wait: TimeInterval) -> TimeInterval { min(wait * 2, max(probeInterval, idleInterval / 2)) }

    static let standard = CaptureCadence()
}

/// Why a capture is wanted. Hard triggers ignore the floor; soft ones are dropped when the screen was just captured.
enum CaptureTrigger: String, Sendable, Equatable {
    case start, app, window, display, settings, idle
    case click, typing, scroll, probe

    var isSoft: Bool {
        switch self {
        case .click, .typing, .scroll, .probe: true
        default: false
        }
    }
}

/// Merges bursts of events into one capture. Pure: the caller supplies the time, so a test needs no clock.
struct TriggerDebouncer: Sendable {
    private(set) var pending: (trigger: CaptureTrigger, due: Date)?
    var cadence: CaptureCadence

    init(cadence: CaptureCadence = .standard) { self.cadence = cadence }

    /// When the held trigger may fire, nil when nothing is held.
    var due: Date? { pending?.due }

    /// Typing and scrolling wait for quiet, so each event of the same kind pushes the deadline out. Anything else fires `debounce` after its
    /// first event. A hard trigger replaces a soft one, and the earliest deadline wins.
    mutating func note(_ trigger: CaptureTrigger, at now: Date) {
        let delay = switch trigger {
        case .typing: cadence.typingPause
        case .scroll: cadence.scrollStop
        default: cadence.debounce
        }
        guard let held = pending else { pending = (trigger, now + delay); return }
        let keep = held.trigger.isSoft && !trigger.isSoft ? trigger : held.trigger
        let due = held.trigger == trigger && (trigger == .typing || trigger == .scroll) ? now + delay : min(held.due, now + delay)
        pending = (keep, due)
    }

    /// The trigger to act on at `now`, or nil when none is due or a soft one is dropped by the floor of `lastCapture`.
    mutating func take(at now: Date, lastCapture: Date?) -> CaptureTrigger? {
        guard let held = pending, now >= held.due else { return nil }
        pending = nil
        if held.trigger.isSoft, let lastCapture, now.timeIntervalSince(lastCapture) < cadence.softFloor { return nil }
        return held.trigger
    }
}
