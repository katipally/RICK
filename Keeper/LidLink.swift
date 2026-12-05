import Foundation
import os
import RPower

/// The keeper's end of the root helper. A helper that is missing, not approved, or silent just answers false.
@MainActor final class LidLink {
    private static let answerWithin = 3.0
    private var connection: NSXPCConnection?

    /// `ok` when the helper confirms the requested state, else its refusal if it gave one. `lease` is how long the helper keeps it on without another call.
    func set(_ on: Bool, lease: Int = 0) async -> (ok: Bool, error: String?) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(ok: Bool, error: String?), Never>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<(ok: Bool, error: String?), Never>?>(initialState: continuation)
            let answer: @Sendable (Bool, String?) -> Void = { ok, error in pending.withLock { let held = $0; $0 = nil; return held }?.resume(returning: (ok, error)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerWithin) { answer(false, nil) }
            let failed: @Sendable (Error) -> Void = { _ in answer(false, nil) }
            let replied: @Sendable (Bool, String?) -> Void = { ok, error in answer(ok, error) }
            guard let remote = connect().remoteObjectProxyWithErrorHandler(failed) as? any LidHelperProtocol else { return answer(false, nil) }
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
