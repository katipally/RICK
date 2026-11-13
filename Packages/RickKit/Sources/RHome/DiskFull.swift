import Foundation

/// A save that failed because the disk has no room, in words a person can act on.
public struct DiskFullError: LocalizedError {
    public let saving: String
    public init(saving: String) { self.saving = saving }
    public var errorDescription: String? { "Disk is full: Rick couldn't save \(saving). Free some space and try again." }
}

public enum DiskFull {
    /// Whether the error, or one it wraps, is POSIX ENOSPC or Cocoa's out-of-space write error.
    public static func matches(_ error: any Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return true }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? any Error).map(matches) ?? false
    }

    /// `DiskFullError` when the disk is full, otherwise the error unchanged.
    public static func mapped(_ error: any Error, saving what: String) -> any Error {
        matches(error) ? DiskFullError(saving: what) : error
    }
}
