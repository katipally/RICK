import AppKit
import Observation
import RChat
import RComputer
import RHome
import RMCP
import RStore
import SwiftUI

/// "Show Rick how": the person does a task once, Rick watches and drafts a skill, and the person reads it, changes it and saves it.
/// One recording at a time. Nothing is kept until Save, and Stop Everything throws a recording away.
@MainActor @Observable
final class DemoSession {
    static let shared = DemoSession()

    enum Phase { case idle, recording, reviewing }

    struct Schedule: Equatable {
        var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: .now) ?? .now
        var weekdaysOnly = false
        var runOnceNow = false
    }

    private(set) var phase = Phase.idle
    private(set) var stepCount = 0
    private(set) var reachedLimit = false
    private(set) var typingBlind = false
    var draft = DemoDraft(name: "", description: "", instructions: "")
    var schedule: Schedule?
    var error: String?

    @ObservationIgnored private var recorder: DemoRecorder?
    @ObservationIgnored private var procedure: DemoProcedure?
    @ObservationIgnored private weak var core: RickCore?
    @ObservationIgnored private let indicator = DemoIndicatorPanel()
    @ObservationIgnored private let review = DemoReviewWindow()

    var isRecording: Bool { phase == .recording }

    func toggle(core: RickCore) {
        if isRecording { Task { await finish() } } else { start(core: core) }
    }

    func start(core: RickCore) {
        guard phase == .idle else { return }
        self.core = core
        error = nil
        let recorder = DemoRecorder(extraSensitiveApps: core.settingsFile.value.sensitiveApps)
        recorder.onChange = { [weak self] in self?.follow() }
        do { try recorder.start() } catch {
            self.error = error.localizedDescription
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return
        }
        self.recorder = recorder
        typingBlind = !recorder.capturesTyping
        phase = .recording
        indicator.show(session: self)
    }

    /// Ends the recording and opens the draft for review.
    func finish() async {
        guard let recorder, phase == .recording else { return }
        self.recorder = nil
        let steps = await recorder.stop()
        guard phase == .recording else { return }
        indicator.hide()
        guard !steps.isEmpty else { phase = .idle; error = String(localized: "Nothing was recorded."); return }
        draft = DemoSkillDrafter.draft(from: steps)
        procedure = DemoProcedure(from: steps)
        schedule = nil
        error = nil
        phase = .reviewing
        review.show(session: self)
    }

    /// Throws the recording or the draft away. Safe when idle.
    func cancel() {
        recorder?.cancel()
        recorder = nil
        indicator.hide()
        review.close()
        procedure = nil
        phase = .idle
        stepCount = 0
    }

    /// Installs the reviewed skill, and the routine when the person asked for one. The window stays open with the reason when either fails.
    func save() async {
        guard phase == .reviewing, let core else { return }
        error = nil
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-demo-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let installed: RickSkill
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try draft.source.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            if let procedure, !procedure.steps.isEmpty { try procedure.write(to: folder) }
            installed = try await core.skillLibrary.install(from: folder)
            await core.refreshSkills()
        } catch {
            self.error = (error as? ChatError)?.userMessage ?? error.localizedDescription
            return
        }
        if let schedule {
            let calendar = Calendar.current
            let days = schedule.weekdaysOnly ? [2, 3, 4, 5, 6] : []
            let routine = RoutineDraft(name: String(localized: "Demo: \(installed.name)"), prompt: "$\(installed.name) Do this task now.",
                                       schedule: .daily(hour: calendar.component(.hour, from: schedule.time), minute: calendar.component(.minute, from: schedule.time), weekdays: days))
            do { _ = try await RoutineStore(database: core.database).add(routine) } catch {
                self.error = String(localized: "The skill is saved, but the routine was not: \(error.localizedDescription)")
                self.schedule = nil
                return
            }
            if schedule.runOnceNow {
                do {
                    guard let delegate = core.delegate else { throw ChatError.unavailable(String(localized: "Rick cannot start a task right now.")) }
                    _ = try await delegate.start(brief: routine.prompt, userWords: "", history: [], from: nil)
                } catch {
                    self.error = String(localized: "The routine is saved, but the run did not start: \(error.localizedDescription)")
                    self.schedule = nil
                    return
                }
            }
        }
        cancel()
    }


    /// Plays a saved skill's recorded procedure as a background task, so Stop Everything ends it and every action asks what it would ask for any task.
    func replay(_ skill: String, core: RickCore) {
        Task {
            do {
                guard let delegate = core.delegate else { throw ChatError.unavailable(String(localized: "Rick cannot start a task right now.")) }
                error = nil
                _ = try await delegate.start(brief: "$\(skill) Do what its recorded steps describe now, with list_apps, get_window_state and run_steps, reading the window before each act.", userWords: "", history: [], from: nil)
            } catch { self.error = (error as? ChatError)?.userMessage ?? error.localizedDescription }
        }
    }

    private func follow() {
        guard let recorder else { return }
        stepCount = recorder.steps.count
        reachedLimit = recorder.reachedLimit
    }
}
