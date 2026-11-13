import Darwin
import Foundation

/// What was learned the last time a Chromium or Electron process was asked for its page tree, tied to the process lifetime so a relaunch under a reused pid is asked again.
struct WebEnablement: Equatable, Sendable {
    struct Stamp: Equatable, Sendable { var seconds: UInt64; var microseconds: UInt64 }
    enum Wait: Equatable, Sendable {
        case complete
        case timedOut(attempts: Int, at: ContinuousClock.Instant)
    }
    enum Attempt: Equatable, Sendable {
        /// `complete` tells whether the tree is known to be there.
        case skip(complete: Bool)
        case run(priorTimeouts: Int)
    }

    static let maxAttempts = 3
    /// A wait that found no web area is not repeated sooner than this, so a page without one costs a full wait once per backoff.
    static let retryBackoff = Duration.seconds(30)

    var stamp: Stamp
    var wait: Wait

    static func next(cached: WebEnablement?, observed: Stamp?, now: ContinuousClock.Instant) -> Attempt {
        guard let cached, let observed, cached.stamp == observed else { return .run(priorTimeouts: 0) }
        switch cached.wait {
        case .complete: return .skip(complete: true)
        case .timedOut(let attempts, let at):
            return attempts < maxAttempts && now - at >= retryBackoff ? .run(priorTimeouts: attempts) : .skip(complete: false)
        }
    }

    /// Kernel start time of the process; nil when it is gone or unreadable.
    static func startStamp(pid: pid_t) -> Stamp? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Stamp(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
