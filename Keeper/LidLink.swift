import Foundation
import os
import RPower

/// The keeper's end of the root helper. A helper that is missing, not approved, or silent just answers false.
@MainActor final class LidLink {
    private static let answerWithin = 3.0
    private var connection: NSXPCConnection?

    /// True when the helper confirms the requested state. `lease` is how long the helper keeps it on without another call.
    func set(_ on: Bool, lease: Int = 0) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: continuation)
            let answer: @Sendable (Bool) -> Void = { value in pending.withLock { let held = $0; $0 = nil; return held }?.resume(returning: value) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerWithin) { answer(false) }
            let failed: @Sendable (Error) -> Void = { _ in answer(false) }
            let replied: @Sendable (Bool, String?) -> Void = { ok, _ in answer(ok) }
            guard let remote = connect().remoteObjectProxyWithErrorHandler(failed) as? any LidHelperProtocol else { return answer(false) }
            remote.setLidAwake(on, leaseSeconds: lease, reply: replied)
        }
    }

    private func connect() -> NSXPCConnection {
        if let connection { return connection }
        let created = NSXPCConnection(machServiceName: PowerIdentity.lidHelperService, options: .privileged)
        created.remoteObjectInterface = NSXPCInterface(with: (any LidHelperProtocol).self)
        let id = ObjectIdentifier(created)
        created.invalidationHandler = { @Sendable [weak self] in
            Task { @MainActor in if self?.connection.map(ObjectIdentifier.init) == id { self?.connection = nil } }
        }
        created.resume()
        connection = created
        return created
    }
}
