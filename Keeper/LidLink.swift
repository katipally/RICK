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
            guard let remote = connect().remoteObjectProxyWithErrorHandler({ _ in answer(false) }) as? any LidHelperProtocol else { return answer(false) }
            remote.setLidAwake(on, leaseSeconds: lease) { ok, _ in answer(ok) }
        }
    }

    private func connect() -> NSXPCConnection {
        if let connection { return connection }
        let created = NSXPCConnection(machServiceName: PowerIdentity.lidHelperService, options: .privileged)
        created.remoteObjectInterface = NSXPCInterface(with: (any LidHelperProtocol).self)
        created.invalidationHandler = { [weak self, weak created] in
            Task { @MainActor in if self?.connection === created { self?.connection = nil } }
        }
        created.resume()
        connection = created
        return created
    }
}
