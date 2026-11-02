import ActivityKit
import Foundation
import RLink

/// Keeps the one Live Activity in step with the phone's own feed while the app runs. When the app is not connected the content goes stale on a timer, so a Lock Screen the
/// Mac is not updating says so instead of showing old news. Updates from the Mac itself need an APNs key and the Push Notifications capability; see docs/phone.md.
/// ActivityKit's `Activity` is not Sendable, so it is only ever looked up and used inside the static functions below.
@MainActor
final class ActivityController {
    /// A background app cannot hear the Mac, so what it shows is called stale after this long unless a push refreshes it.
    static let unattendedLife: TimeInterval = 600

    private var starts: Task<Void, Never>?
    private var report: @Sendable (_ live: String?, _ start: String?) -> Void = { _, _ in }

    /// Reports the hex push tokens ActivityKit hands out: the running activity's, and the one that lets the Mac start an activity while the app is closed.
    func listen(_ report: @escaping @Sendable (_ live: String?, _ start: String?) -> Void) {
        self.report = report
        guard starts == nil else { return }
        starts = Task { for await token in Activity<RickActivityAttributes>.pushToStartTokenUpdates { report(nil, token.hex) } }
    }

    /// `connected`: the app is on screen and linked to the Mac, so the state is current. An approval is stale the moment its window closes.
    func show(_ state: RunActivity?, connected: Bool) async {
        guard let state else { return await Self.end() }
        let stale = state.ask?.expiresAt ?? (connected ? nil : .now.addingTimeInterval(Self.unattendedLife))
        await Self.show(ActivityContent(state: state, staleDate: stale), report: report)
    }

    private nonisolated static func show(_ content: ActivityContent<RunActivity>, report: @escaping @Sendable (String?, String?) -> Void) async {
        if let running = Activity<RickActivityAttributes>.activities.first { return await running.update(content) }
        guard ActivityAuthorizationInfo().areActivitiesEnabled, let started = request(content) else { return }
        Task { for await token in started.pushTokenUpdates { report(token.hex, nil) } }
    }

    private nonisolated static func end() async {
        for running in Activity<RickActivityAttributes>.activities { await running.end(nil, dismissalPolicy: .immediate) }
    }

    /// A build without the push entitlement cannot ask for an update token, so it falls back to an activity only this app updates.
    private nonisolated static func request(_ content: ActivityContent<RunActivity>) -> Activity<RickActivityAttributes>? {
        (try? Activity.request(attributes: RickActivityAttributes(), content: content, pushType: .token)) ?? (try? Activity.request(attributes: RickActivityAttributes(), content: content))
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
