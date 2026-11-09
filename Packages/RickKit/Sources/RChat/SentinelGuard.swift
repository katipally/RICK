import Foundation
import RHome

extension Approver {
    /// The person's Sentinel settings, read at the moment of the call so a change applies at once.
    public var sentinel: SentinelPolicy {
        let current = settings.value
        return SentinelPolicy(mode: current.sentinelMode, allow: current.sentinelAllow, block: current.sentinelBlock)
    }

    /// Sentinel's check before a tool sends a request to `destination`. Returns when it may go. Throws `ChatError.declined` for a blocked domain or one the person refuses.
    /// A domain on neither list asks, and "Always allow" on that card moves it to the allow list. Calls Sentinel does not cover (see `SentinelPolicy.applies`) return at once.
    /// An unattended run has nobody to ask, so a new domain is declined even in Auto mode, which would otherwise allow it.
    public func guardOutbound(_ destination: String, via tool: String, taskID: TaskID?, caller: String) async throws {
        let policy = sentinel, unattended = isUnattended(taskID)
        guard policy.applies(caller: caller, unattended: unattended), let host = Sentinel.host(of: destination) else { return }
        let request = ApprovalRequest(tool: "sentinel", action: "domain", summary: "\(tool) wants to reach \(host).", risk: .read, scope: host, askEveryTime: unattended, taskID: taskID, caller: caller)
        switch policy.verdict(for: host) {
        case .allow:
            return
        case .block:
            await log(request, .refused, by: .policy)
            throw ChatError.declined("Sentinel blocked \(host), which is on the blocked list. Nothing was sent. Do not retry; use another source or tell the user.")
        case .ask:
            try await authorize(request)
            guard settings.value.alwaysAllow.contains(request.key) else { return }
            do { try settings.update { $0.alwaysAllow.removeAll { $0 == request.key }; if !$0.sentinelAllow.contains(host) { $0.sentinelAllow.append(host) } } }
            catch { RickLog.error("Could not save \(host) to the Sentinel allow list: \(error.localizedDescription)") }
        }
    }

    /// Whether `guardOutbound` would return at once for `destination`: Sentinel does not cover it, or its domain is on the allow list. False when it would ask or refuse. No effect.
    public func passesSentinel(_ destination: String, taskID: TaskID?, caller: String) -> Bool {
        let policy = sentinel
        guard policy.applies(caller: caller, unattended: isUnattended(taskID)), let host = Sentinel.host(of: destination) else { return true }
        return policy.verdict(for: host) == .allow
    }

    /// Sentinel's check for a request already under way, such as a redirect or a page that navigates on its own, which cannot stop to ask.
    /// Nil when it may go on; otherwise the reason it may not, written for the model. A domain that is not allowed is refused, so the model can ask by requesting it directly.
    public func refusal(forNewHost destination: String, taskID: TaskID?, caller: String) async -> String? {
        let policy = sentinel
        guard policy.applies(caller: caller, unattended: isUnattended(taskID)), let host = Sentinel.host(of: destination) else { return nil }
        switch policy.verdict(for: host) {
        case .allow: return nil
        case .block:
            await log(ApprovalRequest(tool: "sentinel", action: "domain", summary: "A redirect or page went to \(host).", risk: .read, scope: host, taskID: taskID, caller: caller), .refused, by: .policy)
            return "Sentinel blocked \(host), which is on the blocked list. Nothing was sent. Do not retry; use another source or tell the user."
        case .ask: return "It went to a new domain, \(host), that the user has not allowed, so Rick stopped it. Request \(host) directly (web fetch or browse open) to ask the user."
        }
    }
}
