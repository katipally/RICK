import AppKit
import AVFoundation
import CoreServices
import EventKit
import RApps
import RChat
import RComputer
import RTools

/// The system permissions Rick can use, all optional. Status comes from the probes the rest of the app reads, and asking reuses `ComputerPermissions` and `LiveContacts`.
enum SystemAccess: CaseIterable, Identifiable {
    case microphone, computerUse, systemAudio, inputMonitoring, calendar, reminders, contacts

    /// `notAsked` for Computer use (Accessibility and Screen Recording) and Input Monitoring means not allowed: macOS does not say whether Rick asked.
    /// `unchecked` is for a grant macOS gives no way to read, such as System Audio Recording.
    /// `needsAccessibility` and `needsScreenRecording` are Computer use with one of its two grants on and the other off.
    enum Status: Sendable { case allowed, notAsked, denied, restricted, unchecked, needsAccessibility, needsScreenRecording }

    var id: Self { self }

    var title: String {
        switch self {
        case .microphone: String(localized: "Microphone")
        case .computerUse: String(localized: "Computer use")
        case .systemAudio: String(localized: "System Audio Recording")
        case .inputMonitoring: String(localized: "Input Monitoring")
        case .calendar: String(localized: "Calendar")
        case .reminders: String(localized: "Reminders")
        case .contacts: String(localized: "Contacts")
        }
    }

    var reason: String {
        switch self {
        case .microphone: String(localized: "So you can talk to Rick. Dictation runs on this Mac.")
        case .computerUse: String(localized: "So Rick can see and operate any app for you. This asks for Accessibility, then Screen Recording. macOS may ask you to restart Rick.")
        case .systemAudio: String(localized: "Optional. So Rick can hear the other people on a call you say yes to recording. macOS has no way to check this, so Rick finds out when a meeting records. If a meeting records only your side, allow Rick in System Settings under Privacy & Security > Screen & System Audio Recording.")
        case .inputMonitoring: String(localized: "Optional. So Rick pauses when you press a key or click in an app it is using, or touch the mouse while it drives your pointer, and waits for you to resume. Without this, press ⌘Esc to stop Rick.")
        case .calendar: String(localized: "So Rick can read and add your events.")
        case .reminders: String(localized: "So Rick can read and add your reminders.")
        case .contacts: String(localized: "So Rick can look up the people you mention.")
        }
    }

    var symbol: String {
        switch self {
        case .microphone: "mic"
        case .computerUse: "cursorarrow.rays"
        case .systemAudio: "speaker.wave.2"
        case .inputMonitoring: "keyboard"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .contacts: "person.crop.circle"
        }
    }

    /// Grants Rick works well without, which setup tucks away.
    var isOptional: Bool { self == .systemAudio || self == .inputMonitoring }

    /// Whether Rick can raise the system's own prompt.
    var canPrompt: Bool { self != .systemAudio }

    /// Their prompt shows once and their status cannot tell a dismissed prompt from a refusal, so the pane stays on offer beside it.
    var promptShowsOnce: Bool { self == .computerUse || self == .inputMonitoring }

    var settings: URL {
        switch self {
        case .computerUse: SystemFacts.live.grant(.accessibility) == .granted ? ComputerPermissions.screenRecordingSettings : ComputerPermissions.accessibilitySettings
        case .systemAudio: Self.pane("Privacy_AudioCapture")
        case .inputMonitoring: ComputerPermissions.inputMonitoringSettings
        case .microphone: Self.pane("Privacy_Microphone")
        case .calendar: Self.pane("Privacy_Calendars")
        case .reminders: Self.pane("Privacy_Reminders")
        case .contacts: Self.pane("Privacy_Contacts")
        }
    }

    static let automationSettings = pane("Privacy_Automation")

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
        case .computerUse:
            switch (SystemFacts.live.grant(.accessibility) == .granted, SystemFacts.live.grant(.screenRecording) == .granted) {
            case (true, true): .allowed
            case (true, false): .needsScreenRecording
            case (false, true): .needsAccessibility
            case (false, false): .notAsked
            }
        case .systemAudio: .unchecked
        case .inputMonitoring: ComputerPermissions.inputMonitoring ? .allowed : .notAsked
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
        case .computerUse: await Self.requestComputerUse()
        case .inputMonitoring: ComputerPermissions.requestInputMonitoring()
        case .calendar:
            let store = EKEventStore()
            _ = try? await store.requestFullAccessToEvents()
        case .reminders:
            let store = EKEventStore()
            _ = try? await store.requestFullAccessToReminders()
        case .contacts: await LiveContacts.shared.requestAccess()
        case .systemAudio: break
        }
    }

    /// Screen Recording takes effect only in a new process. A helper waits for this one to exit and then opens the app: a second instance opened while this one is still quitting would see an older Rick and yield.
    @MainActor static func restartRick() throws {
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sh")
        helper.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh", "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundleURL.path]
        try helper.run()
        NSApp.terminate(nil)
    }

    /// One prompt at a time: Accessibility first, then Screen Recording once Accessibility is answered or `accessibilityWait` has passed. Prompts already answered are skipped.
    private static let accessibilityWait = Duration.seconds(20)

    @MainActor private static func requestComputerUse() async {
        if !(await ComputerPermissions.refreshed().accessibility) {
            ComputerPermissions.requestAccessibility()
            let deadline = ContinuousClock.now + accessibilityWait
            while ContinuousClock.now < deadline, !(await ComputerPermissions.refreshed().accessibility) {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        if !(await ComputerPermissions.refreshed().screenRecording) { ComputerPermissions.requestScreenRecording() }
    }
}

/// An installed app Rick has AppleScript shortcuts for, with whether macOS lets Rick script it.
struct SpeedUpApp: Identifiable, Sendable, Equatable {
    let bundleID: String
    let name: String
    let granted: Bool
    var id: String { bundleID }

    private static let candidates: [(bundleID: String, name: String)] = AppMapStore.bundled
        .filter { map in map.commands.contains { if case .appleScript = $0.backend { true } else { false } } }
        .map { ($0.bundleID, $0.appName) }

    /// The candidates installed on this Mac, by name, with their grants read without prompting. Off the main thread. O(candidates).
    static func installed() async -> [SpeedUpApp] {
        await Task.detached {
            candidates.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }
                .map { SpeedUpApp(bundleID: $0.bundleID, name: $0.name, granted: AutomationConsent.isGranted($0.bundleID)) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }.value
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
