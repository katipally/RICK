import Foundation
import Testing
@testable import RChat
@testable import RTools

private final class FakeControls: SystemControlling, @unchecked Sendable {
    var level: Int?, mute: Bool? = false
    var pressed: [SystemKey] = []
    var denyKeys = false
    init(level: Int? = 50) { self.level = level }
    func volume() -> Int? { level }
    func setVolume(_ percent: Int) -> Bool { guard level != nil else { return false }; level = percent; return true }
    func muted() -> Bool? { mute }
    func setMuted(_ on: Bool) -> Bool { guard mute != nil else { return false }; mute = on; return true }
    func press(_ key: SystemKey, times: Int) throws {
        if denyKeys { throw ChatError.unavailable("Rick is not allowed to press system keys.") }
        pressed += Array(repeating: key, count: times)
    }
}

private final class FakeTimers: Scheduling, @unchecked Sendable {
    var entries: [ScheduleEntry] = []
    var added: [ScheduleRequest] = []
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { ScheduleEntry(id: "", kind: request.kind, title: request.title, summary: "once", next: [request.when], isTimer: request.timer) }
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        added.append(request)
        var entry = try plan(request)
        entry.id = "rm_\(added.count)"
        entries.append(entry)
        return entry
    }
    func list() async throws -> [ScheduleEntry] { entries }
    func entry(_ id: String) async throws -> ScheduleEntry? { entries.first { $0.id == id } }
    func cancel(_ id: String) async throws -> ScheduleEntry? {
        guard let found = entries.first(where: { $0.id == id }) else { return nil }
        entries.removeAll { $0.id == id }
        return found
    }
    func runs(of id: String) async throws -> [ScheduleRun]? { nil }
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry? { nil }
}

@MainActor
struct SystemToolTests {
    private func tool(_ h: Harness, _ controls: FakeControls = FakeControls(), timers: (any Scheduling)? = nil, readOnly: Bool = false, granted: Bool = true) -> SystemTool {
        let gate = ToolGate(approver: h.approver, trace: h.trace, results: ResultBudget(contextTokens: 16_384), readOnly: readOnly, undo: h.undo)
        return SystemTool(gate: gate, controls: controls, process: h.process, scheduler: timers, calendar: h.system.calendar, now: h.system.now, granted: { _ in granted })
    }

    @Test func volumeIsClampedToZeroAndOneHundredAndNeverAsks() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let controls = FakeControls(level: 95)
        let system = tool(h, controls)
        #expect(try await system.call(arguments: .init(action: .volume_up)) == "Volume 100%.")
        #expect(try await system.call(arguments: .init(action: .volume_set, value: 150)) == "Volume 100%.")
        #expect(try await system.call(arguments: .init(action: .volume_set, value: -5)) == "Volume 0%.")
        controls.level = 5
        #expect(try await system.call(arguments: .init(action: .volume_down)) == "Volume 0%.")
        controls.level = 50
        #expect(try await system.call(arguments: .init(action: .volume_down, value: 15)) == "Volume 35%.")
        #expect(try await system.call(arguments: .init(action: .volume_get)) == "Volume 35%.")
        #expect(try await system.call(arguments: .init(action: .volume_up, value: Int.max)) == "Volume 100%.")
        #expect(try await system.call(arguments: .init(action: .volume_down, value: Int.min)) == "Volume 0%.")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func raisingTheVolumeUnmutes() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let controls = FakeControls()
        controls.mute = true
        let system = tool(h, controls)
        #expect(try await system.call(arguments: .init(action: .volume_get)) == "Volume 50%, muted.")
        _ = try await system.call(arguments: .init(action: .volume_up))
        #expect(controls.mute == false)
        #expect(try await system.call(arguments: .init(action: .mute)) == "Muted." && controls.mute == true)
        #expect(try await system.call(arguments: .init(action: .unmute)) == "Unmuted.")
    }

    @Test func anOutputWithoutVolumeFallsBackToAppleScriptAndThenSaysSo() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        h.process.reply { $0.arguments.contains { $0.contains("get volume settings") } ? ProcessResult(output: "30,false\n") : ProcessResult() }
        let system = tool(h, FakeControls(level: nil))
        #expect(try await system.call(arguments: .init(action: .volume_get)) == "Volume 30%.")
        #expect(try await system.call(arguments: .init(action: .volume_set, value: 60)) == "Volume 60%.")
        #expect(h.process.specs.contains { $0.arguments.contains("set volume output volume 60") })
        h.process.reply { _ in ProcessResult(status: 1, output: "missing value") }
        #expect(try await system.call(arguments: .init(action: .volume_get)).contains("no volume control"))
    }

    @Test func aReadOnlyTurnRefusesChangesAndStillReads() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let controls = FakeControls()
        let timers = FakeTimers()
        let system = tool(h, controls, timers: timers, readOnly: true)
        for action in [SystemAction.volume_set, .mute, .brightness_up, .media_next, .lock_screen, .dark_mode, .focus_on, .sleep_display] {
            #expect(try await system.call(arguments: .init(action: action, value: 10)).contains("nothing was changed"), "\(action)")
        }
        #expect(try await system.call(arguments: .init(action: .timer_start, value: 60)).contains("nothing was changed"))
        #expect(try await system.call(arguments: .init(action: .volume_get)) == "Volume 50%.")
        #expect(try await system.call(arguments: .init(action: .timer_list)) == "No timers are running.")
        #expect(controls.level == 50 && controls.pressed.isEmpty && timers.added.isEmpty && h.process.specs.isEmpty)
    }

    @Test func missingOrBadValuesComeBackAsShortFixes() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let system = tool(h, timers: FakeTimers())
        #expect(try await system.call(arguments: .init(action: .volume_set)).contains("Give value"))
        #expect(try await system.call(arguments: .init(action: .timer_start)).contains("Give value"))
        #expect(try await system.call(arguments: .init(action: .timer_start, value: 0)).contains("Give value"))
        #expect(try await system.call(arguments: .init(action: .timer_start, value: 90_000)).contains("24 hours"))
        #expect(try await tool(h).call(arguments: .init(action: .timer_start, value: 60)).contains("not available"))
    }

    @Test func aTimerThatHasFiredIsNotListedAsRunning() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let timers = FakeTimers()
        timers.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Eggs", summary: "once", next: [h.system.now().addingTimeInterval(-180)], isTimer: true)]
        let system = tool(h, timers: timers)
        #expect(try await system.call(arguments: .init(action: .timer_list)) == "No timers are running.")
        timers.entries.append(ScheduleEntry(id: "rm_2", kind: .remind, title: "Tea", summary: "once", next: [h.system.now().addingTimeInterval(60)], isTimer: true))
        let listed = try await system.call(arguments: .init(action: .timer_list))
        #expect(listed.contains("Tea") && !listed.contains("Eggs"))
    }

    @Test func timersStartListAndCancelThroughTheScheduler() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let timers = FakeTimers()
        timers.entries = [ScheduleEntry(id: "rm_9", kind: .remind, title: "Call Sam", summary: "once", next: [])]
        let system = tool(h, timers: timers)
        let started = try await system.call(arguments: .init(action: .timer_start, value: 600, label: "Pasta"))
        #expect(started.contains("rm_1") && started.contains(Duration.seconds(600).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))))
        #expect(timers.added.first?.title == "Pasta" && timers.added.first?.kind == .remind && timers.added.first?.timer == true)
        #expect(timers.added.first?.when == h.system.now().addingTimeInterval(600))
        #expect(started.contains("[Undo with id"))
        let listed = try await system.call(arguments: .init(action: .timer_list))
        #expect(listed.contains("rm_1") && listed.contains("Pasta") && !listed.contains("Call Sam"))
        #expect(try await system.call(arguments: .init(action: .timer_cancel, id: "rm_9")).contains("No timer has the id"))
        #expect(try await system.call(arguments: .init(action: .timer_cancel)) == "Cancelled timer rm_1.")
        #expect(timers.entries.map(\.id) == ["rm_9"])
        #expect(try await system.call(arguments: .init(action: .timer_cancel)).contains("No timers are running"))
        _ = try await system.call(arguments: .init(action: .timer_start, value: 60))
        _ = try await system.call(arguments: .init(action: .timer_start, value: 120))
        #expect(try await system.call(arguments: .init(action: .timer_cancel)).contains("Give id"))
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func systemKeysPressTheRightKeysAndAMissingGrantIsAMessage() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let controls = FakeControls()
        let system = tool(h, controls)
        _ = try await system.call(arguments: .init(action: .brightness_down))
        _ = try await system.call(arguments: .init(action: .media_pause))
        _ = try await system.call(arguments: .init(action: .media_next))
        _ = try await system.call(arguments: .init(action: .media_previous))
        _ = try await system.call(arguments: .init(action: .lock_screen))
        #expect(controls.pressed == Array(repeating: .brightnessDown, count: SystemTool.brightnessPresses) + [.playPause, .next, .previous, .lock])
        controls.denyKeys = true
        #expect(try await system.call(arguments: .init(action: .media_next)).contains("not allowed"))
    }

    @Test func darkModeWithoutASystemEventsGrantReturnsNotGrantedAndSendsNothing() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let result = try await tool(h, granted: false).call(arguments: .init(action: .toggle_dark_mode))
        #expect(result.hasPrefix("effect: automation_not_granted\nhint: Per-app control of System Events is off") && result.contains("computer tool on System Settings, Appearance"))
        #expect(h.process.specs.isEmpty)
    }

    @Test func darkModeUsesSystemEventsAndExplainsADeniedAutomation() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        h.process.reply { $0.executable == "/usr/bin/osascript" ? ProcessResult(output: "true\n") : ProcessResult() }
        let system = tool(h)
        #expect(try await system.call(arguments: .init(action: .dark_mode)) == "Dark mode is on.")
        #expect(h.process.specs.last?.arguments.contains { $0.contains("set dark mode to true") } == true)
        _ = try await system.call(arguments: .init(action: .toggle_dark_mode))
        #expect(h.process.specs.last?.arguments.contains { $0.contains("set dark mode to not dark mode") } == true)
        h.process.reply { _ in ProcessResult(status: 1, output: "execution error: Not authorized (-1743)") }
        #expect(try await system.call(arguments: .init(action: .light_mode)).contains("Per-app control of System Events is off"))
    }

    @Test func focusRunsTheUsersShortcutOrExplainsHowToMakeOne() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        h.process.reply { $0.arguments == ["list"] ? ProcessResult(output: "Morning\n") : ProcessResult() }
        let system = tool(h)
        let guidance = try await system.call(arguments: .init(action: .focus_on))
        #expect(guidance.contains("Do Not Disturb On") && guidance.contains("Set Focus") && h.process.specs.count == 1)
        h.process.reply { $0.arguments == ["list"] ? ProcessResult(output: "Morning\nDo Not Disturb Off\n") : ProcessResult() }
        #expect(try await system.call(arguments: .init(action: .focus_off)) == "Ran “Do Not Disturb Off”.")
        #expect(h.process.specs.last?.arguments == ["run", "Do Not Disturb Off"])
    }

    @Test func displaySleepRunsPmsetAndTheToolSitsEarlyInTheDeferralOrder() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        #expect(try await tool(h).call(arguments: .init(action: .sleep_display)) == "Display asleep.")
        #expect(h.process.specs.last?.executable == "/usr/bin/pmset")
        #expect(ToolDeferral.priority.firstIndex(of: "system")! < ToolDeferral.priority.firstIndex(of: "mail")!)
        #expect(h.tools.contains { $0.name == "system" })
    }
}
