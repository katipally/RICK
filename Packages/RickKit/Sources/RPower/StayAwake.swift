import Foundation
import IOKit.pwr_mgt
import os

public enum PowerError: Error, LocalizedError, Equatable {
    case usage(String), refused(String)
    public var errorDescription: String? {
        switch self {
        case .usage(let message), .refused(let message): message
        }
    }
}

/// Holds one power assertion that stops idle system sleep. It is never silent and never open-ended:
/// `status` says when it began, and the system itself drops it at the deadline, on `off`, and when this process dies, however it dies.
public final class StayAwake: Sendable {
    public static let longest = 24 * 3600
    private struct Held { let id: IOPMAssertionID, since: Date, until: Date }
    private let held = OSAllocatedUnfairLock<Held?>(initialState: nil)

    public init() {}
    deinit { off() }

    /// The moment the Mac was first held awake, or nil when it is not. Past the deadline it reads nil even before the system's release lands.
    public func since(now: Date = .now) -> Date? { held.withLock { $0.flatMap { $0.until > now ? $0.since : nil } } }

    /// Holds the Mac awake for `seconds` (1 to a day) from now. Asking again moves the deadline and keeps the original start.
    @discardableResult
    public func on(seconds: Int, now: Date = .now) throws -> Date {
        guard (1...Self.longest).contains(seconds) else { throw PowerError.usage("Stay awake for 1 second to 24 hours.") }
        var id = IOPMAssertionID(0)
        let properties: [String: Any] = [
            "AssertType": "PreventUserIdleSystemSleep", "AssertName": "Rick is keeping this Mac awake", "AssertLevel": 255,
            "TimeoutSeconds": seconds, "TimeoutAction": "TimeoutActionRelease"
        ]
        guard IOPMAssertionCreateWithProperties(properties as CFDictionary, &id) == kIOReturnSuccess else { throw PowerError.refused("The system refused to hold the Mac awake.") }
        let created = id
        return held.withLock { current -> Date in
            if let current { IOPMAssertionRelease(current.id) }
            let began = current?.since ?? now
            current = Held(id: created, since: began, until: now.addingTimeInterval(Double(seconds)))
            return began
        }
    }

    public func off() {
        guard let current = held.withLock({ $0.take() }) else { return }
        IOPMAssertionRelease(current.id)
    }
}

private extension Optional {
    mutating func take() -> Wrapped? { defer { self = nil }; return self }
}
