import Foundation
import os

/// Blocking AX reads cannot be interrupted. Every subsequent mutation must still hold this lease,
/// so a timed-out worker cannot wake up later and send input after its caller has moved on.
final class ComputerActionLease: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (active: true, deadline: ContinuousClock.now))

    init(seconds: Double) { state.withLock { $0.deadline = .now + .milliseconds(Int(seconds * 1000)) } }
    func revoke() { state.withLock { $0.active = false } }
    var isValid: Bool { state.withLock { $0.active && .now < $0.deadline } }
}

struct LeasedComputerBackend: ComputerBackend {
    let base: any ComputerBackend
    let lease: ComputerActionLease
    let app: RunningApp

    var permissions: ComputerPermissions { base.permissions }
    func apps() -> [RunningApp] { base.apps() }
    func root(pid: pid_t) -> any UIElementRef { wrap(base.root(pid: pid)) }
    func focused(pid: pid_t) -> (any UIElementRef)? { base.focused(pid: pid).map(wrap) }
    func open(bundleID: String) async throws -> RunningApp { throw SoftFailure("Open is not available inside an action lease.") }

    private func valid() -> Bool {
        base.permissions.accessibility
            && base.apps().contains { $0.pid == app.pid && $0.bundleID == app.bundleID }
            && lease.isValid
    }
    private func wrap(_ element: any UIElementRef) -> any UIElementRef {
        LeasedElement(base: element, allowed: { valid() })
    }
    func send(key: DesktopKey, to pid: pid_t) throws {
        guard valid() else { throw SoftFailure("Computer action expired or the target app changed. Observe again.") }
        try base.send(key: key, to: pid)
    }
    func type(_ text: String, to pid: pid_t) throws {
        let focus = base.focused(pid: pid)
        for character in text {
            guard valid(), let focus, let current = base.focused(pid: pid),
                  current.isSame(as: focus), !current.node().isSecure else {
                throw SoftFailure("Typing stopped because the action expired or focus changed. Check the text already entered before continuing.")
            }
            // Check again after the potentially blocking focus read.
            guard valid() else { throw SoftFailure("Computer action expired. Some text may already have been entered.") }
            try base.type(String(character), to: pid)
        }
    }
}

private struct LeasedElement: UIElementRef {
    let base: any UIElementRef
    let allowed: @Sendable () -> Bool
    func node() -> UINode { base.node() }
    func children() -> [any UIElementRef] { base.children().map { LeasedElement(base: $0, allowed: allowed) } }
    func actions() -> [String] { base.actions() }
    func perform(_ action: String) -> Bool { allowed() && base.perform(action) }
    func set(_ attribute: String, _ value: UIValue) -> Bool { allowed() && base.set(attribute, value) }
    func number(_ attribute: String) -> Double? { base.number(attribute) }
    func related(_ attribute: String) -> (any UIElementRef)? {
        base.related(attribute).map { LeasedElement(base: $0, allowed: allowed) }
    }
    func isSame(as other: any UIElementRef) -> Bool {
        base.isSame(as: (other as? LeasedElement)?.base ?? other)
    }
}
