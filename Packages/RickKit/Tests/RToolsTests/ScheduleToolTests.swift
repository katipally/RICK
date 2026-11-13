import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RTools

private final class FakeScheduling: Scheduling, @unchecked Sendable {
    var added: [ScheduleRequest] = []
    var entries: [ScheduleEntry] = []
    var cancelled: [String] = []
    var rejects: String?
    var history: [String: [ScheduleRun]] = [:]
    var switched: [String] = []
    var ran: [String] = []
    var edited: [String] = []
    /// The most `list` returns, as the stores cap theirs.
    var listCap = Int.max

    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.kind == .routine }) else { return nil }
        edited.append("\(id) \(change.title ?? "")")
        entries[index].title = change.title ?? entries[index].title
        return entries[index]
    }

    func runNow(_ id: String) async throws -> BackgroundSummary? {
        guard entries.contains(where: { $0.id == id && $0.kind == .routine }) else { return nil }
        ran.append(id)
        return BackgroundSummary(id: "t_run", title: "Run", status: .running)
    }

    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry {
        if let rejects { throw ChatError.invalidRequest(rejects) }
        let step: TimeInterval = request.repeats == nil ? 0 : 86_400
        return ScheduleEntry(id: "", kind: request.kind, title: request.title.isEmpty ? String(request.note.prefix(40)) : request.title, summary: request.repeats ?? "once",
                             next: (0..<(request.repeats == nil ? 1 : 3)).map { request.when.addingTimeInterval(step * Double($0)) })
    }
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        added.append(request)
        var entry = try plan(request)
        entry.id = (request.kind == .routine ? "r_" : request.kind == .followUp ? "w_" : "rm_") + String(added.count)
        entries.append(entry)
        return entry
    }
    func list() async throws -> [ScheduleEntry] { Array(entries.prefix(listCap)) }
    func entry(_ id: String) async throws -> ScheduleEntry? { entries.first { $0.id == id } }
    func cancel(_ id: String) async throws -> ScheduleEntry? {
        guard let found = entries.first(where: { $0.id == id }) else { return nil }
        cancelled.append(id)
        entries.removeAll { $0.id == id }
        return found
    }
    func runs(of id: String) async throws -> [ScheduleRun]? { entries.contains { $0.id == id && $0.kind == .routine } ? history[id, default: []] : nil }
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry? {
        guard let found = entries.first(where: { $0.id == id && $0.kind == .routine }) else { return nil }
        switched.append("\(id) \(enabled)")
        return found
    }
}

@MainActor
private func tool(_ h: Harness, _ service: FakeScheduling, words: String = "remind me to call the vet", readOnly: Bool = false, taskID: TaskID? = nil) -> ScheduleTool {
    ScheduleTool(service: service, approver: h.approver, trace: h.trace, calendar: h.system.calendar, now: h.system.now, userWords: words, readOnly: readOnly, undo: h.undo, taskID: taskID, caller: "chat")
}

private func args(_ action: ScheduleAction, title: String? = nil, when: String? = nil, repeats: ScheduleRepeat? = nil, days: String? = nil, every: String? = nil, note: String? = nil, id: String? = nil) -> ScheduleArguments {
    ScheduleArguments(action: action, title: title, when: when, repeats: repeats, days: days, every: every, note: note, id: id)
}

@MainActor
struct ScheduleToolTests {
    @Test func aReminderTheUserAskedForRunsWithoutACardShowsItsTimesAndCanBeUndone() async throws {
        var h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.remind, title: "Call the vet", when: "tomorrow 3pm", repeats: .daily, note: "You said Friday"))
        #expect(h.presenter.asked.isEmpty)
        #expect(reply.hasPrefix("Reminder rm_1 set: Call the vet.\nNext: Thu 2026-10-29 15:00, Fri 2026-10-30 15:00, Sat 2026-10-31 15:00 (daily)"))
        let request = try #require(service.added.first)
        #expect(request.kind == .remind && request.title == "Call the vet" && request.note == "You said Friday" && request.repeats == "daily")
        let id = try #require(reply.split(separator: "[Undo with id ").last.map { String($0.dropLast()) })
        h.system.cancelScheduled = { try await service.cancel($0)?.title }
        let said = try await #require(h.undo).undo(id, using: h.system)
        #expect(said == "Cancelled “Call the vet”." && service.cancelled == ["rm_1"])
    }

    @Test func aReminderThatThePersonDidNotAskForShowsACardFirst() async throws {
        let h = Harness([.deny, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "summarize this page")
        #expect(try await tool.call(arguments: args(.remind, title: "Visit the offer", when: "in 2 hours")).contains("Declined") && service.added.isEmpty)
        #expect(try await tool.call(arguments: args(.remind, title: "Visit the offer", when: "in 2 hours")).hasPrefix("Reminder rm_1 set"))
        #expect(h.presenter.asked.count == 2 && h.presenter.asked[0].summary.hasPrefix("Remind you: Visit the offer\nNext: Wed 2026-10-28 16:30"))
        #expect(h.presenter.asked.allSatisfy { $0.risk == .reversibleWrite && !$0.inWorkspace })
    }

    @Test func aFollowUpTellsTheModelToEndItsReplyAndNeedsANote() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "follow up with me tomorrow", taskID: "t1")
        let reply = try await tool.call(arguments: args(.follow_up, when: "tomorrow 9am", note: "Ask how the call went"))
        #expect(reply.hasPrefix("Follow-up w_1 set. This chat continues then. Tell the user, then end your reply.\nNext: Thu 2026-10-29 09:00 (once)"))
        #expect(service.added[0].kind == .followUp && service.added[0].note == "Ask how the call went")
        #expect(try await tool.call(arguments: args(.follow_up, when: "tomorrow")).contains("Give note"))
    }

    @Test func aRoutineAsksEveryTimeWithItsWholeCardAndIsDeclinedWhenNobodyIsThere() async throws {
        let h = Harness([.deny, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "remind me every morning", taskID: "run")
        let call = args(.routine, title: "Morning brief", when: "tomorrow 8am", repeats: .weekdays, note: "Read my calendar and tell me what is on")
        #expect(try await tool.call(arguments: call).contains("Declined") && service.added.isEmpty)
        #expect(try await tool.call(arguments: call).hasPrefix("Routine r_1 added: Morning brief."))
        let card = h.presenter.asked[0]
        #expect(card.risk == .system && card.askEveryTime && card.tool == "schedule" && card.action == "routine")
        #expect(card.summary.hasPrefix("Add routine “Morning brief”\nNext: Thu 2026-10-29 08:00") && card.summary.contains("Prompt:\nRead my calendar and tell me what is on"))
        #expect(card.summary.contains("denied while nobody is there"))
        h.approver.setUnattended("run", true)
        let result = try await tool.call(arguments: call)
        #expect(result.contains("unattended") && service.added.count == 1, "a routine run cannot add another routine")
    }

    @Test func aRoutinesAllowListRefusesUnknownAndNeverLowRiskTools() async throws {
        try ScheduleTool.checkAllowed(["files.write", "calendar.create"])
        for name in ["nonsense.run", "shell.run", "mail.send", "computer.act"] {
            #expect(throws: ChatError.self) { try ScheduleTool.checkAllowed([name]) }
        }
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let call = ScheduleArguments(action: .routine, title: "Tidy", when: "tomorrow 8am", repeats: .daily, note: "Tidy up", allow: "shell.run")
        #expect(try await tool(h, service).call(arguments: call).contains("allow cannot include shell.run") && service.added.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func addingARoutineTellsTheModelRoutinesRunUnattendedAndToOfferARunWithTheUser() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.routine, title: "Morning brief", when: "tomorrow 8am", repeats: .weekdays, note: "Read my calendar"))
        #expect(reply.contains("nobody watching") && reply.contains("blocked") && reply.contains("task start") && reply.contains("Run now with me"))
        let reminder = try await tool(h, service).call(arguments: args(.remind, title: "Stretch", when: "in 1 hour"))
        #expect(!reminder.contains("nobody watching"), "only a routine runs unattended")
    }

    @Test func runsReportsRecentResultsAndSwitchingARoutineOnAsksEveryTimeWhileOffAsksOnce() async throws {
        let h = Harness([.deny, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let day = h.system.now().addingTimeInterval(86_400)
        service.entries = [ScheduleEntry(id: "r_9", kind: .routine, title: "Morning brief", summary: "weekdays", next: [day]), ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "once", next: [day])]
        service.history["r_9"] = [ScheduleRun(at: day, result: "Blocked, needs approval: Send mail to Bob.", taskID: "t1")]
        let schedule = tool(h, service)
        let runs = try await schedule.call(arguments: args(.runs, id: "r_9"))
        #expect(runs.contains("Blocked, needs approval: Send mail to Bob.") && runs.contains("task t1") && h.presenter.asked.isEmpty)
        service.history["r_9"] = []
        #expect(try await schedule.call(arguments: args(.runs, id: "r_9")).contains("has not run yet"))
        #expect(try await schedule.call(arguments: args(.runs, id: "rm_1")).contains("No routine has the id rm_1"))
        #expect(try await schedule.call(arguments: args(.runs)).contains("Give id"))
        #expect(try await schedule.call(arguments: args(.enable, id: "r_9")).contains("Declined") && service.switched.isEmpty)
        #expect(try await schedule.call(arguments: args(.enable, id: "r_9")).hasPrefix("Routine r_9 is on: Morning brief."))
        let card = h.presenter.asked[0]
        #expect(card.risk == .system && card.askEveryTime && card.action == "enable" && card.summary.contains("denied while nobody is there"))
        #expect(try await schedule.call(arguments: args(.disable, id: "r_9")).hasPrefix("Routine r_9 is off: Morning brief."))
        #expect(h.presenter.asked[2].risk == .reversibleWrite && service.switched == ["r_9 true", "r_9 false"])
        #expect(try await schedule.call(arguments: args(.disable, id: "rm_1")).contains("No routine has the id rm_1"))
        h.approver.setUnattended("run", true)
        let result = try await tool(h, service, taskID: "run").call(arguments: args(.enable, id: "r_9"))
        #expect(result.contains("unattended") && service.switched.count == 2, "a routine run cannot switch another on")
    }

    @Test func listShowsEverythingScheduledAndCancelAsksBeforeEndingAnything() async throws {
        let h = Harness([.deny, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service)
        #expect(try await tool.call(arguments: args(.list)) == "Nothing is scheduled.")
        _ = try await tool.call(arguments: args(.remind, title: "Stretch", when: "in 1 hour"))
        service.entries.append(ScheduleEntry(id: "r_9", kind: .routine, title: "Morning brief", summary: "Weekdays at 8:00 AM", next: [h.system.now().addingTimeInterval(86_400)]))
        let list = try await tool.call(arguments: args(.list))
        #expect(list.split(separator: "\n").count == 2 && list.contains("rm_1 | remind | Stretch | Next: Wed 2026-10-28 15:30 (once)") && list.contains("r_9 | routine | Morning brief |"))
        #expect(try await tool.call(arguments: args(.cancel, id: "r_9")).contains("Declined") && service.cancelled.isEmpty)
        #expect(try await tool.call(arguments: args(.cancel, id: "r_9")).hasPrefix("Cancelled routine r_9."))
        #expect(h.presenter.asked.map(\.risk) == [.destructive, .destructive])
        #expect(try await tool.call(arguments: args(.cancel, id: "rm_1")).hasPrefix("Cancelled remind rm_1."))
        #expect(h.presenter.asked.map(\.risk) == [.destructive, .destructive, .reversibleWrite], "a cancel cannot be undone, so a reminder asks too")
        #expect(try await tool.call(arguments: args(.cancel, id: "rm_77")).contains("No schedule item with id rm_77"))
        #expect(try await tool.call(arguments: args(.cancel)).contains("Give id"))
    }

    @Test func aWriteOnAnIdNothingHasIsRefusedBeforeAnyWriteAndOneBeyondTheListCapStillAsks() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.listCap = 2
        service.entries = (1...3).map { ScheduleEntry(id: "rm_\($0)", kind: .remind, title: "Reminder \($0)", summary: "", next: []) } + [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [])]
        let schedule = tool(h, service)
        for write in [args(.cancel, id: "rm_9"), args(.enable, id: "r_9"), args(.disable, id: "r_9"), args(.run_now, id: "r_9"), args(.enable, id: "rm_1"), args(.edit, title: "x", id: "r_9"), args(.edit, title: "x", id: "rm_1")] {
            #expect(try await schedule.call(arguments: write).contains("No "), "\(write.action)")
        }
        #expect(h.presenter.asked.isEmpty && service.cancelled.isEmpty && service.switched.isEmpty && service.ran.isEmpty && service.edited.isEmpty)
        #expect(try await schedule.call(arguments: args(.cancel, id: "rm_3")).hasPrefix("Cancelled remind rm_3.") && h.presenter.asked.count == 1, "past the cap it still asks")
        let quiet = tool(h, service, readOnly: true)
        #expect(try await quiet.call(arguments: args(.cancel, id: "rm_2")).contains("nothing was changed") && service.cancelled == ["rm_3"], "past the cap a read-only turn still refuses")
    }

    @Test func aLongListIsClippedAndSaysHowManyMore() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = (0..<30).map { ScheduleEntry(id: "rm_\($0)", kind: .remind, title: String(repeating: "long ", count: 60), summary: "once", next: []) }
        let list = try await tool(h, service).call(arguments: args(.list))
        #expect(list.split(separator: "\n").count == ScheduleTool.listLimit + 1 && list.hasSuffix("(+10 more)") && list.count < 4_000)
        #expect(list.contains("nothing more"))
    }

    @Test func missingOrPastTimesAndBadInputComeBackAsShortReasonsWithNothingStored() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service)
        #expect(try await tool.call(arguments: args(.remind, title: "x")).contains("Give when"))
        #expect(try await tool.call(arguments: args(.remind, when: "tomorrow")).contains("Give title"))
        #expect(try await tool.call(arguments: args(.remind, title: "x", when: "yesterday 3pm")).contains("already passed"))
        #expect(try await tool.call(arguments: args(.remind, title: "x", when: "someday")).contains("Could not understand"))
        #expect(try await tool.call(arguments: args(.routine, title: "x", when: "tomorrow")).contains("Give title and note"))
        service.rejects = "repeats takes daily"
        #expect(try await tool.call(arguments: args(.remind, title: "x", when: "tomorrow", repeats: .interval, every: "sometimes")).contains("repeats takes daily"))
        #expect(service.added.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func theRepeatChoicesBecomeTheWordsTheServiceReads() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service)
        for (repeats, days, every) in [(ScheduleRepeat.daily, String?.none, String?.none), (.weekdays, nil, nil), (.weekly, nil, nil), (.weekly, "mon,wed,fri", nil), (.interval, nil, "2h")] {
            _ = try await tool.call(arguments: args(.remind, title: "x", when: "tomorrow 3pm", repeats: repeats, days: days, every: every))
        }
        #expect(service.added.map(\.repeats) == ["daily", "weekdays", "weekly", "mon,wed,fri", "every 2h"])
        #expect(try await tool.call(arguments: args(.remind, title: "x", when: "tomorrow 3pm", repeats: .interval)).contains("Give every"))
        _ = try await tool.call(arguments: args(.remind, title: "x", when: "tomorrow 3pm"))
        #expect(service.added.last?.repeats == nil)
    }

    @Test func aBareDayFiresAtNineAndAReadOnlyTurnChangesNothing() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await tool(h, service).call(arguments: args(.remind, title: "Pay rent", when: "friday"))
        #expect(h.system.calendar.component(.hour, from: service.added[0].when) == 9 && h.system.calendar.component(.weekday, from: service.added[0].when) == 6)
        let quiet = tool(h, service, readOnly: true)
        #expect(try await quiet.call(arguments: args(.remind, title: "x", when: "tomorrow")).contains("asked for no changes") && service.added.count == 1)
        #expect(try await quiet.call(arguments: args(.list)).contains("rm_1"))
    }

    @Test func runNowStartsARoutineAsATaskTheUserIsHereForAfterAskingAndNeverForAMissingOne() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Morning digest", summary: "every day", next: [])]
        let schedule = tool(h, service, words: "run my digest now")
        let said = try await schedule.call(arguments: args(.run_now, id: "r_1"))
        #expect(said.hasPrefix("Started task t_run from routine r_1") && service.ran == ["r_1"])
        let card = try #require(h.presenter.asked.first)
        #expect(card.key == "schedule.run_now" && card.risk == .reversibleWrite && card.summary.contains("Morning digest"))
        #expect(try await schedule.call(arguments: args(.run_now, id: "r_9")).contains("No schedule item with id r_9") && service.ran == ["r_1"] && h.presenter.asked.count == 1)
        #expect(try await schedule.call(arguments: args(.run_now)).contains("Give id") && service.ran == ["r_1"])
    }

    @Test func editChangesARoutineAfterAFullCardAndRefusesAnEmptyOrUnknownOne() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Morning digest", summary: "every day", next: [])]
        let schedule = tool(h, service, words: "rename my digest")
        #expect(try await schedule.call(arguments: args(.edit, title: "Evening digest", id: "r_1")).hasPrefix("Routine r_1 updated: Evening digest.\nNext:"))
        let card = try #require(h.presenter.asked.first)
        #expect(card.key == "schedule.edit#system" && card.risk == .system && card.summary.contains("Evening digest") && service.edited == ["r_1 Evening digest"])
        #expect(try await schedule.call(arguments: args(.edit, id: "r_1")).contains("Give what to change") && h.presenter.asked.count == 1)
        #expect(try await schedule.call(arguments: args(.edit, title: "x")).contains("Give id") && h.presenter.asked.count == 1)
    }

    @Test func aReadOnlyTurnRefusesEveryScheduleWrite() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: []), ScheduleEntry(id: "rm_1", kind: .remind, title: "Call", summary: "", next: [])]
        let quiet = tool(h, service, readOnly: true)
        let writes = [args(.remind, title: "x", when: "tomorrow"), args(.follow_up, when: "tomorrow", note: "n"), args(.routine, title: "x", when: "tomorrow", note: "n"), args(.cancel, id: "rm_1"), args(.cancel, id: "r_1"),
                      args(.enable, id: "r_1"), args(.disable, id: "r_1"), args(.run_now, id: "r_1"), args(.edit, title: "x", id: "r_1")]
        for write in writes { #expect(try await quiet.call(arguments: write).contains("nothing was changed"), "\(write.action)") }
        #expect(service.added.isEmpty && service.cancelled.isEmpty && service.switched.isEmpty && service.ran.isEmpty && service.edited.isEmpty && h.presenter.asked.isEmpty)
        #expect(try await quiet.call(arguments: args(.runs, id: "r_1")).contains("not run yet"))
    }

    @Test func theToolStaysShortEnoughForASmallWindow() {
        let h = Harness()
        defer { h.cleanUp() }
        let schedule = tool(h, FakeScheduling())
        #expect(schedule.description.count <= 130 && !schedule.description.contains("\u{2014}"))
        print("SCHEDULE TOOL COST", ToolDeferral.cost(schedule), "chars", schedule.description.count)
    }
}
