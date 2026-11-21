import Darwin
import Foundation

/// Identifies a process by its kernel start time, so a relaunch under a reused pid is told from the process judged before.
enum WebEnablement {
    struct Stamp: Equatable, Sendable { var seconds: UInt64; var microseconds: UInt64 }

    /// Kernel start time of the process; nil when it is gone or unreadable.
    static func startStamp(pid: pid_t) -> Stamp? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Stamp(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
