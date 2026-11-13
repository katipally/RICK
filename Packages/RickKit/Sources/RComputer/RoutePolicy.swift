import CoreGraphics
import Foundation
import RHome

/// Decides whether an action may bring an app forward and use the user's own pointer and keyboard. The model never picks the route; this does.
enum RoutePolicy {
    /// With "Let Rick control apps" on an app is `always`, except a sensitive one, which is `ask` every time.
    enum Permission: Sendable, Equatable { case always, ask }
    enum Decision: Sendable, Equatable { case proceed, ask, wait }

    /// How long the user's hands must be off the mouse and keyboard before Rick may take them.
    static let idleNeeded: TimeInterval = 3

    /// Pure. A tap on a button the user pressed for this is the consent, so it goes ahead at once. An `always` app waits for a quiet moment instead of grabbing the
    /// pointer mid-gesture; an `ask` app asks, and the answer is the consent.
    static func decide(_ permission: Permission, idle: TimeInterval, userInitiated: Bool) -> Decision {
        if userInitiated { return .proceed }
        switch permission {
        case .ask: return .ask
        case .always: return idle >= idleNeeded ? .proceed : .wait
        }
    }

    /// Seconds since the user last touched the mouse or keyboard.
    static func userIdle() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0) ?? .null)
    }

    /// Returns when a real action may run. Throws whatever `ask` throws for a declined prompt, and `CancellationError` while waiting.
    /// `permission` and `idle` are read at each pass, so a change while waiting applies at once. Waiting polls every `poll`; O(wait / poll). `waiting` is told when the wait starts and ends.
    @MainActor static func gate(_ permission: () async -> Permission, userInitiated: Bool = false, idle: () -> TimeInterval = userIdle, ask: () async throws -> Void = {},
                     poll: Duration = .milliseconds(250), waiting: (Bool) -> Void = { _ in }) async throws {
        defer { waiting(false) }
        var last: Decision?
        while true {
            let granted = await permission(), quiet = idle()
            let decision = decide(granted, idle: quiet, userInitiated: userInitiated)
            if decision != last { ComputerTrace.log("route_policy permission \(granted), idle \(Int(min(quiet, 9999))) s, user_initiated \(userInitiated) -> \(decision)"); last = decision }
            switch decision {
            case .proceed: return
            case .ask: return try await ask()
            case .wait: waiting(true); try await Task.sleep(for: poll)
            }
        }
    }
}
