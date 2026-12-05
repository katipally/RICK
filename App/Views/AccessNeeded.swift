import AppKit
import Observation
import RChat
import RComputer
import RCore
import RTools

/// A grant that a feature in use is missing, shown in the closed pill and under the reply with the way to its System Settings pane.
/// Accessibility comes first: without it the talk key hears nothing and says nothing. Each one clears by itself once the grant returns.
enum AccessNeeded: Hashable {
    case accessibility, screenRecording
    /// A tool met an app Rick may not script yet. The button raises the macOS prompt itself (`AutomationConsent.grant`).
    case automation(bundleID: String, name: String)
    /// The `safari` tool met Safari's "Allow JavaScript from Apple Events" switched off, which only the person can turn on in Safari.
    case safariJavaScript

    var title: String {
        switch self {
        case .accessibility: String(localized: "Talk key needs Accessibility", comment: "Pill: Accessibility is off for Rick, so holding the talk key does nothing")
        case .screenRecording: String(localized: "Rick can’t see the screen", comment: "Pill and reply note: Screen Recording is off for Rick, so the chat could not look at the screen")
        case .automation(_, let name): String(localized: "Allow Rick to control \(name)", comment: "Pill: macOS Automation permission for the named app is missing, so Rick could not script it")
        case .safariJavaScript: String(localized: "Safari needs one setting for Rick", comment: "Pill: Safari's Allow JavaScript from Apple Events is off, so Use my Safari cannot read or act in pages")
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
        case .automation(let bundleID, let name):
            NoticeAction(title: String(localized: "Allow"), help: String(localized: "macOS asks whether Rick may control \(name). If you said no before, turn Rick on for it in System Settings > Privacy & Security > Automation."),
                         url: AutomationConsent.settingsURL, grant: bundleID)
        case .safariJavaScript:
            NoticeAction(title: String(localized: "Open Safari"), help: String(localized: "In Safari, open Settings > Advanced and turn on Show features for web developers, then turn on Settings > Developer > Allow JavaScript from Apple Events."),
                         url: NSWorkspace.shared.urlForApplication(withBundleIdentifier: SafariConnector.bundleID) ?? URL(filePath: "/Applications/Safari.app"))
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
    /// The latest app a tool could not script (an Automation grant, or Safari's JavaScript setting), until it is granted or `automationShown` passes.
    private(set) var automation: AccessNeeded?
    @ObservationIgnored private var automationFeed: (any NSObjectProtocol)?
    @ObservationIgnored private var safariFeed: (any NSObjectProtocol)?
    @ObservationIgnored private var automationExpiry: Task<Void, Never>?
    /// Not measured: long enough to read the card after the reply, short enough that a request the person ignored does not stay.
    private static let automationShown = Duration.seconds(600)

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
        automationFeed = NotificationCenter.default.addObserver(forName: AutomationConsent.needed, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?[AutomationConsent.bundleIDKey] as? String, let name = note.userInfo?[AutomationConsent.nameKey] as? String else { return }
            Task { @MainActor in self?.ask(bundleID: id, name: name) }
        }
        safariFeed = NotificationCenter.default.addObserver(forName: SafariConnector.javaScriptNeeded, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.show(.safariJavaScript) }
        }
    }

    private func ask(bundleID: String, name: String) {
        guard !AutomationConsent.isGranted(bundleID) else { return }
        show(.automation(bundleID: bundleID, name: name))
    }

    private func show(_ need: AccessNeeded) {
        automation = need
        automationExpiry?.cancel()
        automationExpiry = Task { try? await Task.sleep(for: Self.automationShown); if !Task.isCancelled { automation = nil } }
    }

    /// The pill's Allow button: the macOS prompt, or the Automation pane when macOS no longer asks because the person said no before.
    func grant(_ bundleID: String) async {
        if await AutomationConsent.grant(bundleID) { automation = nil } else { NSWorkspace.shared.open(AutomationConsent.settingsURL) }
    }

    private func recheck() async {
        let now = await ComputerPermissions.refreshed()
        if now.accessibility, !grants.accessibility { onAccessibilityBack() }
        if now != grants { grants = now }
        if case .automation(let id, _) = automation, AutomationConsent.isGranted(id) { automation = nil }
        if now.accessibility && now.screenRecording {
            poll?.cancel(); poll = nil
        } else if poll == nil {
            poll = Task { while !Task.isCancelled { try? await Task.sleep(for: Self.missingInterval, tolerance: Self.missingInterval / 5); await recheck() } }
        }
    }

    func need(talkKey: Bool, latest: [ReplyPart]?) -> AccessNeeded? {
        AccessNeeded.resolve(grants, talkKey: talkKey, latest: latest ?? [])
    }

    /// The app to allow, or Safari's setting, under a reply with a step that stopped on it, while that request stands. Matches the `effect` line the step returned. O(parts).
    func scripting(in parts: [ReplyPart]) -> AccessNeeded? {
        guard let automation else { return nil }
        let effect = automation == .safariJavaScript ? "effect: safari_javascript_off" : "effect: automation_not_granted"
        return parts.contains { if case .tool(let step) = $0 { step.result.contains(effect) } else { false } } ? automation : nil
    }

    /// The closed pill: Accessibility first, then an app to allow, then Screen Recording.
    func need(talkKey: Bool, screenReadFailed: Bool) -> AccessNeeded? {
        let need = AccessNeeded.resolve(grants, talkKey: talkKey, screenReadFailed: screenReadFailed)
        return need == .accessibility ? need : automation ?? need
    }
}
