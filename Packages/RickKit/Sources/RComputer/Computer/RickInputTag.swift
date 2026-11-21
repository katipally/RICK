import CoreGraphics
import Foundation

/// Stamped on `eventSourceUserData` of every event Rick posts to the HID tap, so the watch can tell them from the user's own.
public enum RickInputTag {
    public static let value: Int64 = 0x5249_434B_0001

    /// True for an event Rick posted itself, by its tag or, where a layer dropped the tag, by the pid that made it.
    public static func isOwn(_ event: CGEvent?) -> Bool {
        guard let event else { return false }
        return event.getIntegerValueField(.eventSourceUserData) == value || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }
}
