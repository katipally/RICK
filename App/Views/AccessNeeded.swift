import AppKit
import Observation
import RChat
import RComputer
import RCore

/// A grant that a feature in use is missing, shown in the closed pill and under the reply with the way to its System Settings pane.
/// Accessibility comes first: without it the talk key hears nothing and says nothing. Each one clears by itself once the grant returns.
enum AccessNeeded: Hashable {
    case accessibility, screenRecording

    var title: String {
        switch self {
        case .accessibility: String(localized: "Talk key needs Accessibility", comment: "Pill: Accessibility is off for Rick, so holding the talk key does nothing")
        case .screenRecording: String(localized: "Rick can’t see the screen", comment: "Pill and reply note: Screen Recording is off for Rick, so the chat could not look at the screen")
        }
    }

    var action: NoticeAction {
        switch self {
        case .accessibility:
            NoticeAction(title: String(localized: "Open System Settings"), help: String(localized: "Turn Rick on in System Settings > Privacy & Security > Accessibility, and the talk key works again."),
                         url: ComputerPermissions.accessibilitySettings)
        case .screenRecording:
            NoticeAction(title: String(localized: "Open System Settings"), help: String(localized: "Turn Rick on in System Settings > Privacy & Security > Screen & System Audio Recording, then ask again. macOS may ask to reopen Rick."),
                         url: ComputerPermissions.screenRecordingSettings)
        }
    }

    /// Accessibility while the talk key is on, else Screen Recording while it is off and a step of the latest reply that reads the screen failed. O(parts).
    /// The grant is the system's own preflight (`CGPreflightScreenCaptureAccess`); the failed step only says this reply needed it. The driver names no
    /// Screen Recording code of its own, so nothing reads the step's words.
    static func resolve(_ grants: ComputerPermissions, talkKey: Bool, latest: [ReplyPart]) -> AccessNeeded? {
        resolve(grants, talkKey: talkKey, screenReadFailed: screenReadFailed(in: latest))
    }

    /// `screenReadFailed` is only read while Screen Recording is off.
    static func resolve(_ grants: ComputerPermissions, talkKey: Bool, screenReadFailed: @autoclosure () -> Bool) -> AccessNeeded? {
        if talkKey, !grants.accessibility { return .accessibility }
        guard !grants.screenRecording else { return nil }
        return screenReadFailed() ? .screenRecording : nil
    }

    static func screenReadFailed(in parts: [ReplyPart]) -> Bool {
        parts.contains { if case .tool(let step) = $0 { step.status == .failed && DriverToolNames.observation.contains(step.name) } else { false } }
    }
}

/// The two computer grants, read again when one may have changed: Rick or any other app coming to the front (as a person does leaving System Settings),
/// the system's Accessibility notice, and a computer step that failed. macOS announces no Screen Recording change, and the Accessibility notice is
/// undocumented and skips an app removed from the list, so a slow read runs too, but only while a grant is missing.
@MainActor @Observable
final class AccessWatch {
    static let shared = AccessWatch()
    private(set) var grants = ComputerPermissions.cached
    @ObservationIgnored private var feeds: [Task<Void, Never>] = []
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var onAccessibilityBack: @MainActor () -> Void = {}
    /// Not measured: slow enough to cost nothing while a grant stays off, and the front-app events above usually see it return first.
    private static let missingInterval = Duration.seconds(30)

    /// `onAccessibilityBack` runs when Accessibility returns, so the talk key can install its monitors again.
    func start(onAccessibilityBack: @escaping @MainActor () -> Void) {
        guard feeds.isEmpty else { return }
        self.onAccessibilityBack = onAccessibilityBack
        let sources: [(NotificationCenter, [Notification.Name])] = [
            (.default, [NSApplication.didBecomeActiveNotification, ComputerPermissions.stepFailed]),
            (NSWorkspace.shared.notificationCenter, [NSWorkspace.didActivateApplicationNotification]),
            (DistributedNotificationCenter.default(), [Notification.Name("com.apple.accessibility.api")]),
        ]
        feeds = sources.map { center, names in Task { await ChangeFeed.follow(names, in: center) { await self.recheck() } } }
    }

    private func recheck() async {
        let now = await ComputerPermissions.refreshed()
        if now.accessibility, !grants.accessibility { onAccessibilityBack() }
        if now != grants { grants = now }
        if now.accessibility && now.screenRecording {
            poll?.cancel(); poll = nil
        } else if poll == nil {
            poll = Task { while !Task.isCancelled { try? await Task.sleep(for: Self.missingInterval, tolerance: Self.missingInterval / 5); await recheck() } }
        }
    }

    func need(talkKey: Bool, latest: [ReplyPart]?) -> AccessNeeded? {
        AccessNeeded.resolve(grants, talkKey: talkKey, latest: latest ?? [])
    }

    func need(talkKey: Bool, screenReadFailed: Bool) -> AccessNeeded? {
        AccessNeeded.resolve(grants, talkKey: talkKey, screenReadFailed: screenReadFailed)
    }
}
