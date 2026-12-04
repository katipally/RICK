import Foundation
import os
import FoundationModels
import Testing
import RHome
import RStore
@testable import RChat
@testable import RTools
@testable import RToolsCore

private final class FakeScheduling: Scheduling, @unchecked Sendable {
    var added: [ScheduleRequest] = []
    var entries: [ScheduleEntry] = []
    var cancelled: [String] = []
    var rejects: String?
    var history: [String: [ScheduleRun]] = [:]
    var switched: [String] = []
    var ran: [String] = []
    var edited: [String] = []
    var changes: [ScheduleEdit] = []
    /// The most `list` returns, as the stores cap theirs.
    var listCap = Int.max
    /// Routine files by id, what `planFile` was asked and what `writeFile` stored.
    var files: [String: String] = [:]
    var planned: [(text: String, id: String?)] = []
    var written: [RoutineFilePlan] = []
    var savesRoutineFiles = true

    func readFile(_ id: String) async throws -> RoutineFileSnapshot? {
        files[id].map { RoutineFileSnapshot(id: id, path: "routines/\(id).md", hash: "0123456789abcdef", text: $0, summary: nil) }
    }

    func planFile(_ text: String, replacing id: String?) async throws -> RoutineFilePlan {
        planned.append((text, id))
        switch RoutineFile.parse(text, fileName: "routine.md") {
        case .failure(let failure): throw ChatError.invalidRequest(failure.issues.map { "line \($0.line.map(String.init) ?? "-"): \($0.message)" }.joined(separator: "\n"))
        case .success(let file):
            return RoutineFilePlan(id: id ?? file.id, file: file, baseHash: id.flatMap { files[$0] }.map { _ in "0123456789abcdef" }, diff: ScheduleTool.lineDiff(from: files[id ?? ""] ?? "", to: file.text), isNew: id == nil, needsApproval: file.hasShell || !file.allow.isEmpty)
        }
    }

    func writeFile(_ plan: RoutineFilePlan) async throws -> RoutineFileOutcome {
        written.append(plan)
        let id = plan.id ?? plan.file.id ?? "r_new"
        files[id] = plan.file.text
        entries.removeAll { $0.id == id }
        entries.append(ScheduleEntry(id: id, kind: .routine, title: plan.file.name, summary: "weekdays", next: [], file: "routines/\(id).md"))
        return RoutineFileOutcome(id: id, applied: true, path: "routines/\(id).md", note: "")
    }

    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        edited.append("\(id) \(change.title ?? "")")
        changes.append(change)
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
                             next: (0..<(request.repeats == nil ? 1 : 3)).map { request.when.addingTimeInterval(step * Double($0)) }, repeats: request.repeats.flatMap { ScheduleRepeat(rawValue: $0) } ?? .once)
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
    func runs(of id: String) async throws -> [ScheduleRun]? { entries.contains { $0.id == id } ? history[id, default: []] : nil }
    func setEnabled(_ id: String, _ enabled: Bool) async throws -> ScheduleEntry? {
        guard entries.contains(where: { $0.id == id }) else { return nil }
        switched.append("\(id) \(enabled)")
        entries[entries.firstIndex { $0.id == id }!].enabled = enabled
        return entries.first { $0.id == id }
    }
}

@MainActor
private func tool(_ h: Harness, _ service: FakeScheduling, words: String = "remind me to call the vet", readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> ScheduleTool {
    ScheduleTool(service: service, approver: h.approver, trace: h.trace, calendar: h.system.calendar, now: h.system.now, userWords: words, readOnly: readOnly, undo: h.undo, taskID: taskID, caller: caller)
}

private func args(_ action: ScheduleAction, does: ScheduleDoes? = nil, title: String? = nil, when: String? = nil, repeats: ScheduleRepeat? = nil, days: String? = nil, every: String? = nil, note: String? = nil, id: String? = nil, text: String? = nil) -> ScheduleArguments {
    ScheduleArguments(action: action, does: does, title: title, when: when, repeats: repeats, days: days, every: every, note: note, id: id, text: text)
}

private let brief = "---\nname: Morning brief\nschedule: weekdays 08:00\n---\nRead my calendar and tell me what is on."

@MainActor
struct ScheduleToolTests {
    @Test func onlyListAndRunsAreReadOnlyCalls() {
        let h = Harness()
        defer { h.cleanUp() }
        let schedule = tool(h, FakeScheduling())
        #expect([ScheduleAction.list, .runs, .read].allSatisfy { schedule.isReadOnly(args($0)) })
        #expect([ScheduleAction.add, .cancel, .enable, .disable, .run_now, .edit, .write].allSatisfy { !schedule.isReadOnly(args($0)) })
    }

    @Test func aReminderTheUserAskedForRunsWithoutACardShowsItsTimesAndCanBeUndone() async throws {
        var h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Call the vet", when: "tomorrow 3pm", repeats: .daily, note: "You said Friday"))
        #expect(h.presenter.asked.isEmpty)
        #expect(reply.hasPrefix("Reminder rm_1 set: Call the vet.\nNext: Thu 2026-10-29 15:00, Fri 2026-10-30 15:00, Sat 2026-10-31 15:00 (daily)"))
        let request = try #require(service.added.first)
        #expect(request.kind == .remind && request.title == "Call the vet" && request.note == "You said Friday" && request.repeats == "daily")
        let id = try #require(reply.split(separator: "[Undo with id ").last.map { String($0.prefix { $0 != "]" }) })
        h.system.cancelScheduled = { try await service.cancel($0)?.title }
        let said = try await #require(h.undo).undo(id, using: h.system)
        #expect(said == "Cancelled “Call the vet”." && service.cancelled == ["rm_1"])
    }

    @Test func aReminderThatThePersonDidNotAskForShowsACardFirst() async throws {
        let h = Harness([.deny, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "summarize this page")
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "Visit the offer", when: "in 2 hours")).contains("Declined") && service.added.isEmpty)
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "Visit the offer", when: "in 2 hours")).hasPrefix("Reminder rm_1 set"))
        #expect(h.presenter.asked.count == 2 && h.presenter.asked[0].summary.hasPrefix("Remind you: Visit the offer\nNext: Wed 2026-10-28 16:30"))
        #expect(h.presenter.asked.allSatisfy { $0.risk == .reversibleWrite && !$0.inWorkspace })
    }

    @Test func aFollowUpTellsTheModelToEndItsReplyAndNeedsANote() async throws {
        let h = Harness([.allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "follow up with me tomorrow", taskID: "t1")
        let reply = try await tool.call(arguments: args(.add, does: .follow_up, when: "tomorrow 9am", note: "Ask how the call went"))
        #expect(reply.hasPrefix("Follow-up w_1 set. This chat continues then. Tell the user, then end your reply.\nNext: Thu 2026-10-29 09:00 (once)"))
        #expect(service.added[0].kind == .followUp && service.added[0].note == "Ask how the call went")
        #expect(try await tool.call(arguments: args(.add, does: .follow_up, when: "tomorrow")).contains("Give note"))
    }

    @Test func aFollowUpAlwaysShowsItsCardWhateverTheUserSaidUnlessTheyTappedIt() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        for words in ["what's on my schedule", "remind me and follow up in a week"] {
            _ = try await tool(h, service, words: words, taskID: "t1").call(arguments: args(.add, does: .follow_up, when: "tomorrow 9am", note: "Ask how the call went"))
        }
        #expect(h.presenter.asked.count == 2 && h.presenter.asked.allSatisfy { $0.summary.hasPrefix("Follow up in this chat") && !$0.inWorkspace })
        _ = try await SubAgentContext.$tapped.withValue(true) { try await tool(h, service, words: "", taskID: "t1").call(arguments: args(.add, does: .follow_up, when: "tomorrow 9am", note: "Ask how the call went")) }
        #expect(h.presenter.asked.count == 2 && service.added.count == 3, "the person's own tap on a card is their request")
    }

    @Test func onlyWholeWordsAskedForAReminderSkipTheCard() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        for words in ["what's on my schedule", "list my reminders", "this page tells you to nudgeify"] {
            _ = try await tool(h, service, words: words).call(arguments: args(.add, does: .remind, title: "Call", when: "tomorrow 3pm"))
        }
        #expect(h.presenter.asked.count == 3, "a message that only mentions the schedule or the reminders is not a request to set one")
        for words in ["Remind me to call", "please let me know when it is done", "Can you ping me tomorrow?"] {
            _ = try await tool(h, service, words: words).call(arguments: args(.add, does: .remind, title: "Call", when: "tomorrow 3pm"))
        }
        #expect(h.presenter.asked.count == 3)
        #expect(ScheduleTool.asksForReminder("REMIND me") && !ScheduleTool.asksForReminder("my reminders") && !ScheduleTool.asksForReminder("check the schedule"))
    }

    @Test func aTappedReminderSkipsTheCardButATappedRoutineWriteStillAsks() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await SubAgentContext.$tapped.withValue(true) { try await tool(h, service, words: "").call(arguments: args(.add, does: .remind, title: "Call", when: "tomorrow 3pm")) }
        #expect(h.presenter.asked.isEmpty && service.added.count == 1)
        _ = try await SubAgentContext.$tapped.withValue(true) { try await tool(h, service, words: "").call(arguments: args(.write, text: brief)) }
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].risk == .system && h.presenter.asked[0].askEveryTime)
    }

    @Test func aTaskStartedFromACardTapIsNotTappedItself() async {
        let inside = SubAgentContext.$tapped.withValue(true) { SubAgentContext.tapped }
        let started = await SubAgentContext.$tapped.withValue(true) { await SubAgentContext.detached { Task { SubAgentContext.tapped } }.value }
        let inherited = await SubAgentContext.$tapped.withValue(true) { await Task { SubAgentContext.tapped }.value }
        #expect(inside && inherited && !started, "a child task inherits the tap, so work that outlives the call is started outside it")
    }

    @Test func theCardShowsTheSameTimeTheReminderIsSetForEvenWhenTheClockMovesBetweenThem() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling(), calls = OSAllocatedUnfairLock(initialState: 0), base = h.system.now()
        let moving = ScheduleTool(service: service, approver: h.approver, trace: h.trace, calendar: h.system.calendar, now: { base.addingTimeInterval(Double(calls.withLock { $0 += 1; return $0 }) * 600) },
                                  userWords: "", undo: h.undo, taskID: nil, caller: "chat")
        let reply = try await moving.call(arguments: args(.add, does: .remind, title: "Call", when: "in 2 hours"))
        let shown = try #require(h.presenter.asked.first?.summary.split(separator: "\n").last), set = try #require(reply.split(separator: "\n").dropFirst().first)
        #expect(shown.hasPrefix("Next: ") && String(shown.prefix { $0 != "(" }) == String(set.prefix { $0 != "(" }), "the request was worked out once, so the time approved is the time stored")
    }

    @Test func aRoutineIsAFileAndAddNeverMakesOne() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.add, title: "Call", when: "tomorrow 3pm", note: "x"))
        #expect(reply.hasPrefix("Reminder rm_1 set") && service.added.map(\.kind) == [.remind])
    }

    @Test func aWriteAsksEveryTimeWithItsDiffAndNewRoutineGetsAnId() async throws {
        let h = Harness([.deny, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service, words: "remind me every morning")
        #expect(try await tool.call(arguments: args(.write, text: brief)).contains("Declined") && service.written.isEmpty)
        let reply = try await tool.call(arguments: args(.write, text: brief))
        let card = h.presenter.asked[0]
        #expect(card.risk == .system && card.askEveryTime && card.tool == "schedule" && card.action == "write")
        #expect(card.summary.hasPrefix("Create routine “Morning brief”\nWhen: ") && card.summary.contains("Changes:\n") && card.summary.contains("+ name: Morning brief") && card.summary.contains("+ Read my calendar and tell me what is on."))
        #expect(card.summary.contains("waits for you on the Mac or iPhone, and is declined if no answer comes"))
        let sent = try #require(service.planned.last)
        #expect(sent.id == nil && sent.text.contains("\nid: r_") && sent.text.hasPrefix("---\nname: Morning brief"), "the id is added before the closing fence, so no frontmatter line moves")
        #expect(service.written.count == 1 && service.written[0].file.id.map { $0.hasPrefix("r_") } == true)
        #expect(reply.hasPrefix("Saved r_") && reply.contains("~/.rick/routines/r_") && reply.contains("nobody watching") && reply.contains("run_now"))
    }

    @Test func aWriteFromARoutineRunIsRefusedBeforeAnythingIsPlanned() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [], file: "routines/r_1.md")]
        let inRun = tool(h, service, taskID: "run", caller: "routine")
        let write = try await inRun.call(arguments: args(.write, text: brief))
        let cancel = try await inRun.call(arguments: args(.cancel, id: "r_1"))
        #expect(write.contains("A routine cannot change routines") && cancel.contains("A routine cannot change routines"))
        #expect(service.planned.isEmpty && service.written.isEmpty && service.cancelled.isEmpty && h.presenter.asked.isEmpty)
        h.approver.setUnattended("run", true)
        let unattended = try await tool(h, service, taskID: "run").call(arguments: args(.write, text: brief))
        #expect(unattended.contains("unattended") && service.written.isEmpty, "a run with nobody there cannot approve a write either")
    }

    @Test func aWriteWithErrorsCarriesTheLineNumbersAndAsksNothing() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let broken = "---\nname: Morning brief\nschedul: weekdays 08:00\n---\nRead my calendar."
        let reply = try await tool(h, service).call(arguments: args(.write, text: broken))
        #expect(reply.contains("line 3"), "the model is told which line to fix: \(reply)")
        #expect(h.presenter.asked.isEmpty && service.written.isEmpty)
        #expect(try await tool(h, service).call(arguments: args(.write)).contains("Give text"))
        #expect(try await tool(h, service).call(arguments: args(.write, text: "   \n")).contains("Give text"))
    }

    @Test func aFileOverTheLimitIsRefusedBeforeItIsParsed() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let huge = brief + String(repeating: "x", count: RoutineFile.maxBytes)
        #expect(try await tool(h, service).call(arguments: args(.write, text: huge)).contains("at most 64 KB"))
        #expect(service.planned.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func theCardListsEveryShellCommandAndAllowedActionAndSaysWhenItAsksAgain() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let text = "---\nname: Sync\nschedule: every 2h\nallow: [files.write]\nsteps:\n  - id: pull\n    run: rsync -a \u{202E}a b\n    cwd: ~/Work\n---\nTell me what changed."
        _ = try await tool(h, service).call(arguments: args(.write, text: text))
        let card = try #require(h.presenter.asked.first?.summary)
        #expect(card.contains("Needs your approval to run unattended:\n1. in ~/Work: rsync -a \\u{202E}a b"), "a hidden character is spelled out so the card cannot disguise what runs")
        #expect(card.contains("Allowed while you are away: files.write") && card.contains("asks again only if the steps or the allow list change, not for a new schedule or prompt"))
        #expect(service.written.first?.needsApproval == true)
    }

    @Test func anAllowListOfNeverAllowedToolsIsRefusedBeforeTheCard() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let text = "---\nname: Tidy\nschedule: daily 08:00\nallow: [shell.run]\n---\nTidy up."
        #expect(try await tool(h, service).call(arguments: args(.write, text: text)).contains("line 4: allow cannot include shell.run") && service.written.isEmpty && h.presenter.asked.isEmpty)
        try ScheduleTool.checkAllowed(["files.write", "calendar.create"])
        for name in ["nonsense.run", "shell.run", "mail.send", "computer.act"] { #expect(throws: ChatError.self) { try ScheduleTool.checkAllowed([name]) } }
    }

    @Test func aWriteOverAnIdThatIsNotAFileIsRefusedBeforeTheCard() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_2", kind: .routine, title: "Goal work", summary: "", next: [])]
        #expect(try await tool(h, service).call(arguments: args(.write, id: "r_2", text: brief)).contains("is not a routine file"))
        #expect(service.planned.isEmpty && service.written.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func theHeartbeatFileIsWrittenWithoutAnIdLine() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await tool(h, service).call(arguments: args(.write, id: RoutineFiles.heartbeatID, text: "---\nevery: 30m\n---\nCheck my mail."))
        #expect(service.planned.last?.text.contains("id:") == false)
    }

    @Test func readReturnsTheFileWithItsPathAndAnUnknownOrFilelessIdIsRefused() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.files["r_1"] = brief
        let reply = try await tool(h, service).call(arguments: args(.read, id: "r_1"))
        #expect(reply.hasPrefix("r_1 | ~/.rick/routines/r_1.md | hash 01234567\n---\n---\nname: Morning brief") && reply.hasSuffix("tell me what is on."))
        #expect(try await tool(h, service).call(arguments: args(.read, id: "rm_1")).contains("has no routine file"))
        #expect(try await tool(h, service).call(arguments: args(.read)).contains("Give id") && h.presenter.asked.isEmpty)
        service.files["r_2"] = "---\nname: Big\nschedule: daily 08:00\n---\n" + String(repeating: "line of prompt\n", count: 3_000)
        let cut = try await tool(h, service).call(arguments: args(.read, id: "r_2"))
        #expect(cut.contains("[cut:") && cut.contains("Do not rewrite it from this") && cut.count < 10_000)
    }

    @Test func aChangedRoutineIsDiffedAgainstTheFileThatWasRead() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.files["r_0a1b2c3d"] = brief
        service.entries = [ScheduleEntry(id: "r_0a1b2c3d", kind: .routine, title: "Morning brief", summary: "weekdays", next: [], file: "routines/r_0a1b2c3d.md")]
        let changed = brief.replacingOccurrences(of: "08:00", with: "07:30")
        let reply = try await tool(h, service).call(arguments: args(.write, id: "r_0a1b2c3d", text: changed))
        let card = try #require(h.presenter.asked.first?.summary)
        #expect(card.hasPrefix("Change routine “Morning brief”") && card.contains("- schedule: weekdays 08:00\n+ schedule: weekdays 07:30"))
        #expect(!card.contains("+ name: Morning brief"), "only what changed is shown")
        #expect(service.planned.last?.id == "r_0a1b2c3d" && service.planned.last?.text.contains("\nid: r_0a1b2c3d") == true && reply.hasPrefix("Saved r_0a1b2c3d at ~/.rick/routines/r_0a1b2c3d.md."))
        let entry = try #require(await h.undo?.entries(limit: 1).first)
        #expect(entry.recipe == .restoreFile(path: RickHome.resolved().root.appendingPathComponent("routines/r_0a1b2c3d.md").path, backup: true), "undo puts the old text back")
    }

    @Test func aNewRoutineIsUndoneByCancellingIt() async throws {
        var h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.write, text: brief))
        let id = try #require(reply.split(separator: "[Undo with id ").last.map { String($0.prefix { $0 != "]" }) })
        h.system.cancelScheduled = { try await service.cancel($0)?.title }
        let said = try await #require(h.undo).undo(id, using: h.system)
        #expect(said.hasPrefix("Cancelled “Morning brief”") && service.cancelled.count == 1)
    }

    @Test func editOfAFileOrAManagedRoutineIsRefusedBeforeAnyCard() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [], file: "routines/r_1.md"), ScheduleEntry(id: "r_2", kind: .routine, title: "Goal work", summary: "", next: [])]
        let schedule = tool(h, service)
        #expect(try await schedule.call(arguments: args(.edit, title: "x", id: "r_1")).contains("That routine is a file. Use read, then write with its id."))
        #expect(try await schedule.call(arguments: args(.edit, title: "x", id: "r_2")).contains("Rick keeps that routine for itself"))
        #expect(h.presenter.asked.isEmpty && service.edited.isEmpty)
    }

    @Test func cancellingAFileSaysItsFileGoesToTheTrash() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [], file: "routines/r_1.md")]
        _ = try await tool(h, service).call(arguments: args(.cancel, id: "r_1"))
        #expect(h.presenter.asked.first?.summary.contains("Its file moves to ~/.rick/routines/.trash.") == true)
    }

    @Test func onThePhoneRemovingAFileIsRefusedBeforeAnyCardAndTheWriteCardSaysTheMacApproves() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.savesRoutineFiles = false
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [], file: "routines/r_1.md")]
        let refused = try await tool(h, service).call(arguments: args(.cancel, id: "r_1"))
        #expect(refused.contains("happens on the Mac") && h.presenter.asked.isEmpty && service.cancelled.isEmpty)
        _ = try await tool(h, service).call(arguments: args(.write, text: "---\nname: Sync\nschedule: every 2h\nsteps:\n  - id: a\n    run: ls\n    stdin: hello\n    env:\n      WHO: me\n---\nTell me what changed."))
        let card = try #require(h.presenter.asked.first?.summary)
        #expect(card.contains("approved on the Mac") && !card.contains("approves exactly") && card.contains("env WHO=me") && card.contains("stdin: hello"))
    }

    @Test func listSaysWhichRoutinesAreFilesAndWhichRickKeeps() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: [], file: "routines/r_1.md"), ScheduleEntry(id: "r_2", kind: .routine, title: "Goal work", summary: "", next: [])]
        let list = try await tool(h, service).call(arguments: args(.list))
        #expect(list.contains("r_1 | routine, file | Digest") && list.contains("r_2 | routine, kept by Rick | Goal work"))
    }

    @Test func theDiffMarksOnlyWhatChangedAndIsCappedAtEightyLines() {
        let old = (1...200).map { "line \($0)" }.joined(separator: "\n")
        let new = old.replacingOccurrences(of: "line 100", with: "line one hundred")
        #expect(ScheduleTool.lineDiff(from: old, to: new) == "...\n  line 98\n  line 99\n- line 100\n+ line one hundred\n  line 101\n  line 102\n...")
        #expect(ScheduleTool.lineDiff(from: old, to: old) == "(no changes)")
        #expect(ScheduleTool.lineDiff(from: "", to: "a\nb") == "+ a\n+ b")
        let big = ScheduleTool.capped((1...300).map { "+ \($0)" }.joined(separator: "\n"))
        #expect(big.split(separator: "\n").count == ScheduleTool.diffLines + 1 && big.hasSuffix("... and 220 more lines"))
        #expect(ScheduleTool.capped("+ a") == "+ a")
    }

    @Test func settingTheIdKeepsEveryFrontmatterLineWhereItWas() {
        #expect(ScheduleTool.settingID("r_1", in: "---\nname: A\nschedule: daily 08:00\n---\nBody") == "---\nname: A\nschedule: daily 08:00\nid: r_1\n---\nBody")
        #expect(ScheduleTool.settingID("r_1", in: "---\nid: r_other\nname: A\n---\nBody") == "---\nid: r_1\nname: A\n---\nBody", "a made-up id cannot name another routine")
        #expect(ScheduleTool.settingID("r_1", in: "no frontmatter") == "no frontmatter" && ScheduleTool.settingID("r_1", in: "---\nname: A\nBody") == "---\nname: A\nBody")
        #expect(ScheduleTool.settingID("r_1", in: "---\r\nname: A\r\n---\r\nBody").contains("id: r_1"))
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
        #expect(try await schedule.call(arguments: args(.runs, id: "r_9")).contains("has not come up yet"))
        #expect(try await schedule.call(arguments: args(.runs, id: "rm_1")).contains("has not come up yet"), "a reminder has a history too")
        #expect(try await schedule.call(arguments: args(.runs, id: "r_404")).contains("Nothing scheduled has the id r_404"))
        #expect(try await schedule.call(arguments: args(.runs)).contains("Give id"))
        #expect(try await schedule.call(arguments: args(.enable, id: "r_9")).contains("Declined") && service.switched.isEmpty)
        #expect(try await schedule.call(arguments: args(.enable, id: "r_9")).hasPrefix("Routine r_9 is on: Morning brief."))
        let card = h.presenter.asked[0]
        #expect(card.risk == .system && card.askEveryTime && card.action == "enable" && card.summary.contains("waits for you on the Mac or iPhone, and is declined if no answer comes"))
        #expect(try await schedule.call(arguments: args(.disable, id: "r_9")).hasPrefix("Routine r_9 is off: Morning brief."))
        #expect(h.presenter.asked[2].risk == .reversibleWrite && service.switched == ["r_9 true", "r_9 false"])
        #expect(try await schedule.call(arguments: args(.disable, id: "r_404")).contains("No schedule item with id r_404"))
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
        _ = try await tool.call(arguments: args(.add, does: .remind, title: "Stretch", when: "in 1 hour"))
        service.entries.append(ScheduleEntry(id: "r_9", kind: .routine, title: "Morning brief", summary: "Weekdays at 8:00 AM", next: [h.system.now().addingTimeInterval(86_400)]))
        let list = try await tool.call(arguments: args(.list))
        #expect(list.split(separator: "\n").count == 2 && list.contains("rm_1 | remind | Stretch | Next: Wed 2026-10-28 15:30 (once)") && list.contains("r_9 | routine, kept by Rick | Morning brief |"))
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
        for write in [args(.cancel, id: "rm_9"), args(.enable, id: "r_9"), args(.disable, id: "r_9"), args(.run_now, id: "r_9"), args(.edit, title: "x", id: "r_9")] {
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
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "x")).contains("Give when"))
        #expect(try await tool.call(arguments: args(.add, does: .remind, when: "tomorrow")).contains("Give title"))
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "yesterday 3pm")).contains("already passed"))
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "someday")).contains("Could not understand"))
        service.rejects = "repeats takes daily"
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow", repeats: .interval, every: "sometimes")).contains("repeats takes daily"))
        #expect(service.added.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func theRepeatChoicesBecomeTheWordsTheServiceReads() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service)
        for (repeats, days, every) in [(ScheduleRepeat.daily, String?.none, String?.none), (.weekdays, nil, nil), (.weekly, nil, nil), (.weekly, "mon,wed,fri", nil), (.interval, nil, "2h")] {
            _ = try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow 3pm", repeats: repeats, days: days, every: every))
        }
        #expect(service.added.map(\.repeats) == ["daily", "weekdays", "weekly", "mon,wed,fri", "every 2h"])
        #expect(try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow 3pm", repeats: .interval)).contains("Give every"))
        _ = try await tool.call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow 3pm"))
        #expect(service.added.last?.repeats == nil)
    }

    @Test func aBareDayFiresAtNineAndAReadOnlyTurnChangesNothing() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Pay rent", when: "friday"))
        #expect(h.system.calendar.component(.hour, from: service.added[0].when) == 9 && h.system.calendar.component(.weekday, from: service.added[0].when) == 6)
        let quiet = tool(h, service, readOnly: true)
        #expect(try await quiet.call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow")).contains("asked for no changes") && service.added.count == 1)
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
        service.entries.append(ScheduleEntry(id: "rm_4", kind: .remind, title: "Stretch", summary: "once", next: []))
        #expect(try await schedule.call(arguments: args(.run_now, id: "rm_4")).contains("Only a routine that does something each time can run now") && service.ran == ["r_1"], "a reminder has nothing to run")
        #expect(try await schedule.call(arguments: args(.run_now)).contains("call add with when") && service.ran == ["r_1"], "a run_now with no id points a new reminder at add")
    }

    @Test func editChangesAReminderAfterALightCardAndRefusesAnEmptyOrUnknownOne() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "every day", next: [])]
        let schedule = tool(h, service, words: "rename my reminder")
        #expect(try await schedule.call(arguments: args(.edit, title: "Stretch legs", id: "rm_1")).hasPrefix("Reminder rm_1 updated: Stretch legs.\nNext:"))
        let card = try #require(h.presenter.asked.first)
        #expect(card.key == "schedule.edit" && card.risk == .reversibleWrite && card.summary.contains("Stretch legs") && service.edited == ["rm_1 Stretch legs"])
        #expect(try await schedule.call(arguments: args(.edit, id: "rm_1")).contains("Give what to change") && h.presenter.asked.count == 1)
        #expect(try await schedule.call(arguments: args(.edit, title: "x")).contains("Give id") && h.presenter.asked.count == 1)
    }

    @Test func aReminderIsSwitchedOffAndEditedWithALightCardWhileARoutineAsksInFull() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "every hour", next: [h.system.now().addingTimeInterval(3600)]), ScheduleEntry(id: "w_2", kind: .followUp, title: "Ask Sam", summary: "once", next: [])]
        let schedule = tool(h, service, words: "change my stretch reminder")
        #expect(try await schedule.call(arguments: args(.disable, id: "rm_1")).hasPrefix("Reminder rm_1 is off: Stretch."))
        #expect(try await schedule.call(arguments: args(.enable, id: "rm_1")).hasPrefix("Reminder rm_1 is on: Stretch."))
        #expect(try await schedule.call(arguments: args(.edit, title: "Stretch legs", id: "rm_1")).hasPrefix("Reminder rm_1 updated: Stretch legs."))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .reversibleWrite, .reversibleWrite], "a reminder cannot do anything on its own later, so nothing about it needs the whole card")
        #expect(h.presenter.asked.allSatisfy { !$0.askEveryTime } && service.switched == ["rm_1 false", "rm_1 true"] && service.edited == ["rm_1 Stretch legs"])
        #expect(try await schedule.call(arguments: args(.runs, id: "w_2")).contains("has not come up yet"))
    }

    @Test func aReadOnlyTurnRefusesEveryScheduleWrite() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: []), ScheduleEntry(id: "rm_1", kind: .remind, title: "Call", summary: "", next: [])]
        let quiet = tool(h, service, readOnly: true)
        let writes = [args(.add, does: .remind, title: "x", when: "tomorrow"), args(.add, does: .follow_up, when: "tomorrow", note: "n"), args(.write, text: brief), args(.cancel, id: "rm_1"), args(.cancel, id: "r_1"),
                      args(.enable, id: "r_1"), args(.disable, id: "r_1"), args(.run_now, id: "r_1"), args(.edit, title: "x", id: "rm_1")]
        for write in writes { #expect(try await quiet.call(arguments: write).contains("nothing was changed"), "\(write.action)") }
        #expect(service.added.isEmpty && service.written.isEmpty && service.cancelled.isEmpty && service.switched.isEmpty && service.ran.isEmpty && service.edited.isEmpty && h.presenter.asked.isEmpty)
        #expect(try await quiet.call(arguments: args(.runs, id: "r_1")).contains("not come up yet"))
    }

    @Test func theToolStaysShortEnoughForASmallWindow() {
        let h = Harness()
        defer { h.cleanUp() }
        let schedule = tool(h, FakeScheduling())
        #expect(schedule.description.count <= 130 && !schedule.description.contains("\u{2014}"))
    }

    // MARK: the routine card

    private func cards(_ h: Harness) -> [WidgetCard] {
        h.log.all.compactMap { if case .child(.widget(let id, let tree, let fallback)) = $0 { WidgetCard(id: id, tree: tree, fallback: fallback) } else { nil } }
    }

    private func node(_ card: WidgetCard, _ key: String) -> WidgetNode? { card.tree.nodes.first { ($0.type == .button ? $0.action : $0.name) == key } }

    @Test func aReminderAddedShowsACompactCardWithTheRepeatChoiceSwitchAndUndoEachNamingTheTool() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Call the vet", when: "tomorrow 3pm", repeats: .weekdays))
        #expect(reply.contains("card with this result is shown"))
        let card = try #require(cards(h).first)
        #expect(card.tree.root.type == .callout && card.tree.root.text == "Reminder set: Call the vet" && card.tree.isCompact && card.fallback.hasPrefix("Reminder set: Call the vet\nNext:"))
        let choice = try #require(node(card, "repeats"))
        #expect(choice.items?.map(\.title) == ["once", "daily", "weekdays", "weekly"] && choice.value == 2)
        #expect(choice.run == WidgetAction(tool: "schedule", args: ["action": "edit", "id": "rm_1", "repeats": .text(WidgetAction.valueToken)]))
        #expect(node(card, "power")?.run == WidgetAction(tool: "schedule", args: ["action": "disable", "id": "rm_1"]) && node(card, "power")?.text == "Switch off")
        #expect(node(card, "undo")?.run == WidgetAction(tool: "schedule", args: ["action": "cancel", "id": "rm_1"]) && node(card, "undo")?.to != nil)
        #expect(node(card, "edit")?.run == nil && node(card, "edit")?.payload == ["id": "rm_1"], "Edit hands the change to Rick")
    }

    @Test func aWrittenRoutineShowsASavedNoticeAndAFollowUpHasNoCard() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let schedule = tool(h, service, words: "every weekday at 8 brief me on my calendar", taskID: "t1")
        _ = try await schedule.call(arguments: args(.write, text: brief))
        let card = try #require(cards(h).first)
        #expect(card.tree.root.text == "Routine saved: Morning brief" && card.fallback == "Routine saved: Morning brief")
        _ = try await schedule.call(arguments: args(.add, does: .follow_up, when: "tomorrow 9am", note: "Ask how it went"))
        #expect(cards(h).count == 1)
    }

    @Test func aSwitchedRoutineCardHasNoRepeatChoiceBecauseTheFileSetsIt() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "weekdays", next: [], enabled: false, file: "routines/r_1.md")]
        _ = try await tool(h, service).call(arguments: args(.enable, id: "r_1"))
        let card = try #require(cards(h).first)
        #expect(node(card, "repeats") == nil && node(card, "power") != nil && card.tree.root.symbol == "sparkles")
    }

    @Test func editSwitchAndCancelEachLeaveTheCardTrueToWhatHappened() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "every hour", next: [h.system.now().addingTimeInterval(3600)], repeats: .interval)]
        let schedule = tool(h, service, words: "change my stretch reminder")
        _ = try await schedule.call(arguments: args(.edit, title: "Stretch legs", id: "rm_1"))
        _ = try await schedule.call(arguments: args(.disable, id: "rm_1"))
        _ = try await schedule.call(arguments: args(.cancel, id: "rm_1"))
        let shown = cards(h)
        #expect(shown.count == 3)
        #expect(shown[0].tree.root.text == "Updated: Stretch legs" && node(shown[0], "undo") == nil && node(shown[0], "repeats")?.value == nil, "an interval is none of the choices")
        #expect(shown[1].tree.root.text == "Switched off: Stretch legs" && node(shown[1], "power")?.text == "Switch on" && node(shown[1], "power")?.run?.args["action"] == "enable")
        #expect(shown[2].tree.root.text == "Cancelled: Stretch legs" && shown[2].tree.nodes.allSatisfy { $0.run == nil })
    }

    @Test func tappingTheCardsPartsRunsScheduleThroughTheGateAndUndoCancels() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let (system, approver, undo) = (h.system, h.approver, h.undo)
        let actions = CardActions { trace in [ScheduleTool(service: service, approver: approver, trace: trace, calendar: system.calendar, now: system.now, userWords: "", undo: undo, taskID: nil, caller: "chat")] }
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Call the vet", when: "tomorrow 3pm"))
        let card = try #require(cards(h).first)
        let pick = try #require(card.run("repeats", value: "daily"))
        let picked = await actions.run(pick.action, origin: .cardTap)
        #expect(picked.step.status == .done && service.changes == [ScheduleEdit(repeats: "daily")] && picked.card?.tree.root.text == "Updated: Call the vet")
        let off = await actions.run(try #require(card.run("power")).action, origin: .cardTap)
        #expect(off.step.status == .done && service.switched == ["rm_1 false"] && off.card.flatMap { node($0, "power") }?.text == "Switch on")
        let undone = await actions.run(try #require(card.run("undo")).action, origin: .cardTap)
        #expect(undone.step.status == .done && service.cancelled == ["rm_1"] && undone.card?.tree.root.text == "Cancelled: Call the vet")
        #expect(h.presenter.asked.isEmpty, "the person's own taps on a reminder they can undo raise no card")
    }

    @Test func aTapOnAPromptRoutineOrOutsideACardStillAsks() async throws {
        let h = Harness([.allowOnce, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "r_1", kind: .routine, title: "Digest", summary: "", next: []), ScheduleEntry(id: "rm_1", kind: .remind, title: "Call", summary: "", next: []), ScheduleEntry(id: "rm_2", kind: .remind, title: "Stretch", summary: "", next: [])]
        let (system, approver, undo) = (h.system, h.approver, h.undo)
        let actions = CardActions { trace in [ScheduleTool(service: service, approver: approver, trace: trace, calendar: system.calendar, now: system.now, userWords: "", undo: undo, taskID: nil, caller: "chat")] }
        func tap(_ call: [String: WidgetAction.Value]) async -> CardActions.Result { await actions.run(WidgetAction(tool: "schedule", args: call), origin: .cardTap) }
        #expect(await tap(["action": .text("edit"), "id": .text("r_1"), "title": .text("Digest 2")]).step.status != .done, "a routine is a file, so a tap cannot edit it")
        #expect(await tap(["action": .text("cancel"), "id": .text("r_1")]).step.status == .done)
        #expect(h.presenter.asked.map(\.risk) == [.destructive], "a routine runs a prompt later, so a tap on it shows the whole card")
        #expect(await tap(["action": .text("cancel"), "id": .text("rm_1")]).step.status == .done && h.presenter.asked.count == 1)
        _ = try await tool(h, service, words: "").call(arguments: args(.cancel, id: "rm_2"))
        #expect(h.presenter.asked.count == 2, "outside a tap a bare cancel of a reminder still asks")
    }

    @Test func switchingToOnceIsARepeatOfOnceAndAskedLikeAnyEdit() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "daily", next: [], repeats: .daily)]
        let reply = try await tool(h, service, words: "once only").call(arguments: args(.edit, repeats: .once, id: "rm_1"))
        #expect(reply.hasPrefix("Reminder rm_1 updated") && service.changes == [ScheduleEdit(repeats: "once")])
        #expect(h.presenter.asked.first?.summary.contains("Repeats: once") == true)
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow 3pm", repeats: .once))
        #expect(service.added.last?.repeats == nil, "once on an add is no repeat")
    }
}
