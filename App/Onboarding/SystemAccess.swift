import AppKit
import AVFoundation
import CoreServices
import EventKit
import RChat
import RComputer
import RTools

/// The system permissions Rick can use, all optional. Status comes from the probes the rest of the app reads, and asking reuses `ComputerPermissions` and `LiveContacts`.
enum SystemAccess: CaseIterable, Identifiable {
    case microphone, accessibility, screenRecording, systemAudio, inputMonitoring, automation, calendar, reminders, contacts

    /// `notAsked` for Accessibility, Screen Recording and Input Monitoring means not allowed: macOS does not say whether Rick asked.
    /// `unchecked` is for a grant macOS gives no way to read, such as System Audio Recording.
    enum Status: Sendable { case allowed, notAsked, denied, restricted, unchecked }

    var id: Self { self }

    var title: String {
        switch self {
        case .microphone: String(localized: "Microphone")
        case .accessibility: String(localized: "Accessibility")
        case .screenRecording: String(localized: "Screen Recording")
        case .systemAudio: String(localized: "System Audio Recording")
        case .inputMonitoring: String(localized: "Input Monitoring")
        case .automation: String(localized: "Automation")
        case .calendar: String(localized: "Calendar")
        case .reminders: String(localized: "Reminders")
        case .contacts: String(localized: "Contacts")
        }
    }

    var reason: String {
        switch self {
        case .microphone: String(localized: "So you can talk to Rick. Dictation runs on this Mac.")
        case .accessibility: String(localized: "So Rick can read and operate other apps for you.")
        case .screenRecording: String(localized: "So Rick can look at an app's window when it needs to, and remember your screen if you turn on Time Travel. macOS may ask you to restart Rick.")
        case .systemAudio: String(localized: "Optional. So Rick can hear the other people on a call you say yes to recording. macOS has no way to check this, so Rick finds out when a meeting records. If a meeting records only your side, allow Rick in System Settings under Privacy & Security > Screen & System Audio Recording.")
        case .inputMonitoring: String(localized: "Optional. So Rick can tell when you press a key while it uses your keyboard, and stop. Moving the mouse stops it without this.")
        case .automation: String(localized: "So Rick can send mail and messages for you. macOS asks the first time Rick sends one.")
        case .calendar: String(localized: "So Rick can read and add your events.")
        case .reminders: String(localized: "So Rick can read and add your reminders.")
        case .contacts: String(localized: "So Rick can look up the people you mention.")
        }
    }

    var symbol: String {
        switch self {
        case .microphone: "mic"
        case .accessibility: "accessibility"
        case .screenRecording: "record.circle"
        case .systemAudio: "speaker.wave.2"
        case .inputMonitoring: "keyboard"
        case .automation: "gearshape.2"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.crop.circle"
        }
    }

    /// Whether Rick can raise the system's own prompt. Automation is asked only when Rick first sends something.
    var canPrompt: Bool { self != .automation && self != .systemAudio }

    /// Their prompt shows once and their status cannot tell a dismissed prompt from a refusal, so the pane stays on offer beside it.
    var promptShowsOnce: Bool { self == .accessibility || self == .screenRecording || self == .inputMonitoring }

    var settings: URL {
        switch self {
        case .accessibility: ComputerPermissions.accessibilitySettings
        case .screenRecording: ComputerPermissions.screenRecordingSettings
        case .systemAudio: Self.pane("Privacy_AudioCapture")
        case .inputMonitoring: ComputerPermissions.inputMonitoringSettings
        case .microphone: Self.pane("Privacy_Microphone")
        case .automation: Self.pane("Privacy_Automation")
        case .calendar: Self.pane("Privacy_Calendars")
        case .reminders: Self.pane("Privacy_Reminders")
        case .contacts: Self.pane("Privacy_Contacts")
        }
    }

    private static func pane(_ name: String) -> URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?\(name)")! }

    /// Reads the grant without asking. Accessibility makes a short call to the Dock, so callers read off the main thread.
    var status: Status {
        switch self {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .allowed
            case .notDetermined: .notAsked
            case .restricted: .restricted
            default: .denied
            }
        case .accessibility: SystemFacts.live.grant(.accessibility) == .granted ? .allowed : .notAsked
        case .screenRecording: SystemFacts.live.grant(.screenRecording) == .granted ? .allowed : .notAsked
        case .systemAudio: .unchecked
        case .inputMonitoring: ComputerPermissions.inputMonitoring ? .allowed : .notAsked
        case .automation: Self.automationStatus()
        case .calendar: Status(SystemFacts.live.grant(.calendar))
        case .reminders: Status(SystemFacts.live.grant(.reminders))
        case .contacts: Status(SystemFacts.live.grant(.contacts))
        }
    }

    /// Every row's status at once, off the main thread. O(rows).
    static func current() async -> [SystemAccess: Status] {
        await Task.detached { Dictionary(uniqueKeysWithValues: SystemAccess.allCases.map { ($0, $0.status) }) }.value
    }

    /// Raises the system prompt, or does nothing for a grant that has none.
    @MainActor func request() async {
        switch self {
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .accessibility: ComputerPermissions.requestAccessibility()
        case .screenRecording: ComputerPermissions.requestScreenRecording()
        case .inputMonitoring: ComputerPermissions.requestInputMonitoring()
        case .calendar:
            let store = EKEventStore()
            _ = try? await store.requestFullAccessToEvents()
        case .reminders:
            let store = EKEventStore()
            _ = try? await store.requestFullAccessToReminders()
        case .contacts: await LiveContacts.shared.requestAccess()
        case .automation, .systemAudio: break
        }
    }

    private static let automationTargets = ["com.apple.mail", "com.apple.MobileSMS"]
    private static let permitted: OSStatus = 0
    private static let notPermitted: OSStatus = -1743

    /// Asks the system without prompting, and only of the apps already running, since a closed one cannot be asked and Rick must not open it.
    private static func automationStatus() -> Status {
        let results = automationTargets.filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }.map { permission(for: $0) }
        if results.contains(permitted) { return .allowed }
        return results.contains(notPermitted) ? .denied : .notAsked
    }

    private static func permission(for bundleID: String) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        return withExtendedLifetime(target) { AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) }
    }
}

private extension SystemAccess.Status {
    init(_ grant: Grant) {
        switch grant {
        case .granted: self = .allowed
        case .notAsked: self = .notAsked
        case .denied: self = .denied
        }
    }
}
