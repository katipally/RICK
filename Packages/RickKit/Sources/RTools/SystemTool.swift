import Foundation
import FoundationModels
import RChat
import RToolsCore

@Generable public enum SystemAction: String, Sendable {
    case volume_get, volume_set, volume_up, volume_down, mute, unmute, brightness_up, brightness_down
    case dark_mode, light_mode, toggle_dark_mode, media_play, media_pause, media_next, media_previous
    case focus_on, focus_off, timer_start, timer_list, timer_cancel, lock_screen, sleep_display
}

@Generable public struct SystemArguments: Sendable {
    public var action: SystemAction
    @Guide(description: "volume_set: percent 0 to 100. volume_up, volume_down: step, default 10. timer_start: length in seconds") public var value: Int?
    @Guide(description: "timer_start: what it is for") public var label: String?
    @Guide(description: "timer_cancel: from timer_list. Omit when one timer runs") public var id: String?
}

/// Siri-style Mac controls in one call. Each is reversible, so it runs without a card; a read-only turn still refuses every change.
public struct SystemTool: Tool, ReadOnlyCall {
    public let name = "system"
    public let description = "Mac controls: volume, mute, brightness, dark mode, media, Do Not Disturb, countdown timers, lock, display sleep. Dark mode returns automation_not_granted when per-app control is off: use the driver tools on System Settings, Appearance. Otherwise prefer this over them."
    static let volumeStep = 10
    /// Brightness keys move a sixteenth of the range each, so a few presses make a visible change.
    static let brightnessPresses = 4
    static let longestTimer = 86_400
    static let reads: Set<SystemAction> = [.volume_get, .timer_list]
    let gate: ToolGate
    let controls: any SystemControlling
    let process: any ProcessRunning
    let scheduler: (any Scheduling)?
    let calendar: Calendar
    let now: @Sendable () -> Date
    var granted: @Sendable (String) -> Bool = AutomationConsent.isGranted

    public func isReadOnly(_ a: SystemArguments) -> Bool { Self.reads.contains(a.action) }

    public func call(arguments a: SystemArguments) async throws -> String {
        try await gate.run(name, a.action.rawValue, a.label ?? a.value.map(String.init) ?? "", ask: {
            Self.reads.contains(a.action) ? nil : Ask("Mac control: \(a.action.rawValue.replacing("_", with: " "))" + (a.value.map { " \($0)" } ?? ""), .reversibleWrite, workspace: true)
        }) {
            switch a.action {
            case .volume_get: return describe(try await levels())
            case .volume_set:
                guard let value = a.value else { throw ChatError.invalidRequest("Give value, 0 to 100.") }
                return try await setVolume(Self.clamp(value))
            case .volume_up, .volume_down:
                guard let current = try await levels().volume else { throw Self.noVolume }
                let step = min(max(a.value.map { Int(min($0.magnitude, 100)) } ?? Self.volumeStep, 1), 100)
                return try await setVolume(Self.clamp(current + (a.action == .volume_up ? step : -step)))
            case .mute, .unmute: return try await setMuted(a.action == .mute)
            case .brightness_up, .brightness_down:
                try controls.press(a.action == .brightness_up ? .brightnessUp : .brightnessDown, times: Self.brightnessPresses)
                return "Brightness \(a.action == .brightness_up ? "raised" : "lowered"). Rick cannot read or set an exact level, and a display without brightness keys ignores it."
            case .dark_mode: return try await appearance("true")
            case .light_mode: return try await appearance("false")
            case .toggle_dark_mode: return try await appearance("not dark mode")
            case .media_play, .media_pause:
                try controls.press(.playPause, times: 1)
                return "Sent play/pause to the app that owns Now Playing. It toggles, so if nothing was playing it started playback."
            case .media_next: try controls.press(.next, times: 1); return "Skipped to the next track."
            case .media_previous: try controls.press(.previous, times: 1); return "Went to the previous track."
            case .focus_on, .focus_off: return try await focus(on: a.action == .focus_on)
            case .timer_start: return try await startTimer(a)
            case .timer_list: return try await listTimers()
            case .timer_cancel: return try await cancelTimer(a)
            case .lock_screen: try controls.press(.lock, times: 1); return "Locking the screen."
            case .sleep_display:
                let result = try await process.run(ProcessSpec("/usr/bin/pmset", ["displaysleepnow"], timeout: .seconds(10)))
                guard result.status == 0 else { throw ChatError.invalidRequest("The display did not sleep: " + Page.clip(result.output.nonEmpty ?? "exit \(result.status)", 200)) }
                return "Display asleep."
            }
        }
    }

    // MARK: sound

    static let noVolume = ChatError.unavailable("This output has no volume control, as with some HDMI and display speakers. Change it on the device.")

    static func clamp(_ percent: Int) -> Int { min(max(percent, 0), 100) }

    private var script: AppleScript { AppleScript(process: process) }

    /// The output's volume and mute from CoreAudio, or from AppleScript for a device CoreAudio cannot read.
    private func levels() async throws -> (volume: Int?, muted: Bool?) {
        var found = (controls.volume(), controls.muted())
        if found.0 == nil || found.1 == nil, let text = try? await script.run("set s to get volume settings\nreturn ((output volume of s) as text) & \",\" & ((output muted of s) as text)", [], app: "the volume control") {
            let parts = text.split(separator: ",").map(String.init)
            if parts.count == 2 { found = (found.0 ?? Int(parts[0]), found.1 ?? (parts[1] == "missing value" ? nil : parts[1] == "true")) }
        }
        guard found.0 != nil else { throw Self.noVolume }
        return found
    }

    private func describe(_ levels: (volume: Int?, muted: Bool?)) -> String {
        "Volume \(levels.volume ?? 0)%" + (levels.muted == true ? ", muted." : ".")
    }

    private func setVolume(_ percent: Int) async throws -> String {
        if !controls.setVolume(percent) { _ = try await script.run("set volume output volume \(percent)", [], app: "the volume control") }
        if percent > 0, controls.muted() == true { _ = try await setMuted(false) }
        return "Volume \(percent)%."
    }

    private func setMuted(_ on: Bool) async throws -> String {
        if !controls.setMuted(on) { _ = try await script.run("set volume output muted \(on)", [], app: "the volume control") }
        return on ? "Muted." : "Unmuted."
    }

    // MARK: appearance and focus

    /// `value` is an AppleScript boolean expression for dark mode.
    private func appearance(_ value: String) async throws -> String {
        guard granted("com.apple.systemevents") else { return AutomationConsent.notGrantedReply("System Events", bundleID: "com.apple.systemevents", use: "System Settings, Appearance") }
        let on = try await script.run("tell application \"System Events\"\ntell appearance preferences\nset dark mode to \(value)\nreturn dark mode\nend tell\nend tell", [], app: "System Events", bundleID: "com.apple.systemevents")
        return "Dark mode is \(on == "true" ? "on" : "off")."
    }

    /// Do Not Disturb has no public switch. Rick runs the user's own shortcut for it, and says how to make one when there is none.
    private func focus(on: Bool) async throws -> String {
        let wanted = on ? ["do not disturb on", "focus on"] : ["do not disturb off", "focus off"]
        let listed = try await process.run(ProcessSpec("/usr/bin/shortcuts", ["list"], timeout: .seconds(15)))
        let found = listed.status == 0 ? listed.output.split(separator: "\n").map(String.init).first { wanted.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) } : nil
        guard let found else {
            return "Do Not Disturb has no public switch, so Rick needs a shortcut. Tell the user to open Shortcuts, make one named “Do Not Disturb \(on ? "On" : "Off")” with the Set Focus action (Do Not Disturb, \(on ? "On" : "Off")), then ask again. Control Center works meanwhile."
        }
        let result = try await process.run(ProcessSpec("/usr/bin/shortcuts", ["run", found], timeout: .seconds(30)))
        guard result.status == 0 else { throw ChatError.invalidRequest("Shortcut failed: " + Page.clip(result.output.nonEmpty ?? "exit \(result.status)", 300)) }
        return "Ran “\(found)”."
    }

    // MARK: timers

    /// Timers are once reminders marked as timers, so one that ends fires through the same notification and spoken path.
    /// A fired reminder stays live until someone marks it done, so only a timer whose end is still ahead counts as running.
    private func timers() async throws -> [ScheduleEntry] {
        guard let scheduler else { throw ChatError.unavailable("Timers are not available here.") }
        return try await scheduler.list().filter { $0.isTimer && ($0.next.first ?? .distantPast) > now() }
    }

    private func startTimer(_ a: SystemArguments) async throws -> String {
        guard let scheduler else { throw ChatError.unavailable("Timers are not available here.") }
        guard let seconds = a.value, seconds >= 1 else { throw ChatError.invalidRequest("Give value, the timer length in seconds.") }
        guard seconds <= Self.longestTimer else { throw ChatError.invalidRequest("Timers run up to 24 hours. Use schedule for a later reminder.") }
        let length = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        let added = try await scheduler.add(ScheduleRequest(kind: .remind, title: a.label.nonEmpty.map { Page.clip($0, 80) } ?? length, when: now().addingTimeInterval(Double(seconds)), timer: true))
        try? await gate.journal(name, "Start a timer", .cancelScheduled(id: added.id))
        return "Timer \(added.id) set for \(length). Rick notifies you when it ends."
    }

    private func listTimers() async throws -> String {
        let running = try await timers()
        return running.isEmpty ? "No timers are running." : running.map { "\($0.id) | \(Page.clip($0.title, 80)) | ends \($0.next.first.map { calendar.compact($0) } ?? "soon")" }.joined(separator: "\n")
    }

    private func cancelTimer(_ a: SystemArguments) async throws -> String {
        let running = try await timers()
        let target: ScheduleEntry
        if let id = a.id.nonEmpty {
            guard let match = running.first(where: { $0.id == id }) else { throw ChatError.invalidRequest("No timer has the id \(id). Use timer_list.") }
            target = match
        } else if running.count == 1 {
            target = running[0]
        } else {
            throw ChatError.invalidRequest(running.isEmpty ? "No timers are running." : "Several timers are running. Give id from timer_list.")
        }
        _ = try await scheduler?.cancel(target.id)
        return "Cancelled timer \(target.id)."
    }
}
