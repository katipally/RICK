import Foundation
import os
import RHome
import REngine

/// Has the root helper wake the Mac for the next watch or follow-up that needs it. `IOPMSchedulePowerEvent` and `pmset schedule` both need root, and an app cannot have it, so the wake goes through
/// the helper that already runs `pmset` for the lid. Without the helper approved a sleeping Mac stays asleep, and a missed slot runs once on return.
@MainActor final class WakeScheduler {
    static let shared = WakeScheduler()
    private static let answerWithin = 3.0
    private var connection: NSXPCConnection?

    /// False when the helper is not approved, cannot be reached, or refused the time. Nothing is retried: the scheduler sends the next time after its next tick.
    @discardableResult
    func schedule(_ at: Date?) async -> Bool {
        guard !TestRun.isolated, LidHelperControl.service.status == .enabled else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: continuation)
            let answer: @Sendable (Bool) -> Void = { value in pending.withLock { let held = $0; $0 = nil; return held }?.resume(returning: value) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerWithin) { answer(false) }
            guard let remote = connect().remoteObjectProxyWithErrorHandler({ _ in answer(false) }) as? any LidHelperProtocol else { return answer(false) }
            remote.scheduleWake(at) { ok, why in
                if !ok, let why { RickLog.error("The helper did not schedule a wake: \(why)") }
                answer(ok)
            }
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
