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
    var edited: [String] = []
    var changes: [ScheduleEdit] = []
    /// The most `list` returns, as the stores cap theirs.
    var listCap = Int.max

    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry {
        if let rejects { throw ChatError.invalidRequest(rejects) }
        let step: TimeInterval = request.repeats == nil ? 0 : 86_400
        return ScheduleEntry(id: "", kind: request.kind, title: request.title.isEmpty ? String(request.note.prefix(40)) : request.title, summary: request.repeats ?? "once",
                             next: (0..<(request.repeats == nil ? 1 : 3)).map { request.when.addingTimeInterval(step * Double($0)) }, repeats: request.repeats != nil)
    }
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        added.append(request)
        var entry = try plan(request)
        entry.id = (request.kind == .followUp ? "w_" : "rm_") + String(added.count)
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
    func edit(_ id: String, _ change: ScheduleEdit) async throws -> ScheduleEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        edited.append("\(id) \(change.title ?? "")")
        changes.append(change)
        entries[index].title = change.title ?? entries[index].title
        return entries[index]
    }
}

/// The shared agenda rules over a real store, as the phone uses them: no follow-ups.
private struct AgendaBacked: AgendaScheduling {
    let agenda: AgendaStore
    let now: @Sendable () -> Date
    let zone: @Sendable () -> TimeZone
    var keepsFollowUps: Bool { false }
    func plan(_ request: ScheduleRequest) throws -> ScheduleEntry { try resolve(request, taskID: nil).entry }
    func add(_ request: ScheduleRequest) async throws -> ScheduleEntry {
        let (planned, cadence) = try resolve(request, taskID: nil)
        return try await commit(request, planned: planned, cadence: cadence, chat: nil, taskID: nil)
    }
}

@MainActor
private func tool(_ h: Harness, _ service: any Scheduling, words: String = "remind me to call the vet", readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> ScheduleTool {
    ScheduleTool(service: service, approver: h.approver, trace: h.trace, calendar: h.system.calendar, now: h.system.now, userWords: words, readOnly: readOnly, undo: h.undo, taskID: taskID, caller: caller)
}

private func args(_ action: ScheduleAction, does: ScheduleDoes? = nil, title: String? = nil, when: String? = nil, repeats: ScheduleRepeat? = nil, days: String? = nil, every: String? = nil, note: String? = nil, id: String? = nil) -> ScheduleArguments {
    ScheduleArguments(action: action, does: does, title: title, when: when, repeats: repeats, days: days, every: every, note: note, id: id)
}

/// Text a page or a model could put in any field.
private let hostile: [String] = ["", " ", "\n\n", String(repeating: "x", count: 100_000), String(repeating: "\u{1F600}", count: 5_000), "\u{0}\u{7}\u{1B}[2J", "\u{202E}evil", "'; DROP TABLE agenda; --",
                                 "../../etc/passwd", "%@%@%n", "Europe/Nowhere", "-1", "9223372036854775807", "NaN", "\u{FEFF}"]

@MainActor
struct ScheduleToolTests {
    @Test func onlyListIsAReadOnlyCall() {
        let h = Harness()
        defer { h.cleanUp() }
        let schedule = tool(h, FakeScheduling())
        #expect(schedule.isReadOnly(args(.list)))
        #expect([ScheduleAction.add, .cancel, .edit].allSatisfy { !schedule.isReadOnly(args($0)) })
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

    @Test func aTappedReminderSkipsTheCard() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await SubAgentContext.$tapped.withValue(true) { try await tool(h, service, words: "").call(arguments: args(.add, does: .remind, title: "Call", when: "tomorrow 3pm")) }
        #expect(h.presenter.asked.isEmpty && service.added.count == 1)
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

    @Test func listShowsEverythingScheduledAndCancelAsksBeforeEndingAnything() async throws {
        let h = Harness([.deny, .allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let tool = tool(h, service)
        #expect(try await tool.call(arguments: args(.list)) == "Nothing is scheduled.")
        _ = try await tool.call(arguments: args(.add, does: .remind, title: "Stretch", when: "in 1 hour"))
        service.entries.append(ScheduleEntry(id: "w_9", kind: .followUp, title: "Ask Sam", summary: "once", next: [h.system.now().addingTimeInterval(86_400)]))
        let list = try await tool.call(arguments: args(.list))
        #expect(list.split(separator: "\n").count == 2 && list.contains("rm_1 | remind | Stretch | Next: Wed 2026-10-28 15:30 (once)") && list.contains("w_9 | followUp | Ask Sam |"))
        #expect(try await tool.call(arguments: args(.cancel, id: "w_9")).contains("Declined") && service.cancelled.isEmpty)
        #expect(try await tool.call(arguments: args(.cancel, id: "w_9")).hasPrefix("Cancelled followUp w_9."))
        #expect(try await tool.call(arguments: args(.cancel, id: "rm_1")).hasPrefix("Cancelled remind rm_1."))
        #expect(h.presenter.asked.map(\.risk) == [.reversibleWrite, .reversibleWrite, .reversibleWrite], "a cancel cannot be undone, so it asks")
        #expect(try await tool.call(arguments: args(.cancel, id: "rm_77")).contains("No schedule item with id rm_77"))
        #expect(try await tool.call(arguments: args(.cancel)).contains("Give id"))
    }

    @Test func aWriteOnAnIdNothingHasIsRefusedBeforeAnyCardAndOneBeyondTheListCapStillAsks() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.listCap = 2
        service.entries = (1...3).map { ScheduleEntry(id: "rm_\($0)", kind: .remind, title: "Reminder \($0)", summary: "", next: []) }
        let schedule = tool(h, service)
        for write in [args(.cancel, id: "rm_9"), args(.edit, title: "x", id: "rm_9")] { #expect(try await schedule.call(arguments: write).contains("No "), "\(write.action)") }
        #expect(h.presenter.asked.isEmpty && service.cancelled.isEmpty && service.edited.isEmpty)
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

    @Test func aReadOnlyTurnRefusesEveryScheduleWrite() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "w_1", kind: .followUp, title: "Ask", summary: "", next: []), ScheduleEntry(id: "rm_1", kind: .remind, title: "Call", summary: "", next: [])]
        let quiet = tool(h, service, readOnly: true)
        let writes = [args(.add, does: .remind, title: "x", when: "tomorrow"), args(.add, does: .follow_up, when: "tomorrow", note: "n"), args(.cancel, id: "rm_1"), args(.cancel, id: "w_1"), args(.edit, title: "x", id: "rm_1")]
        for write in writes { #expect(try await quiet.call(arguments: write).contains("nothing was changed"), "\(write.action)") }
        #expect(service.added.isEmpty && service.cancelled.isEmpty && service.edited.isEmpty && h.presenter.asked.isEmpty)
    }

    @Test func theToolStaysShortEnoughForASmallWindow() {
        let h = Harness()
        defer { h.cleanUp() }
        let schedule = tool(h, FakeScheduling())
        #expect(schedule.description.count <= 130 && !schedule.description.contains("\u{2014}"))
    }

    // MARK: the reminder card

    private func cards(_ h: Harness) -> [WidgetCard] {
        h.log.all.compactMap { if case .child(.widget(let id, let tree, let fallback)) = $0 { WidgetCard(id: id, tree: tree, fallback: fallback) } else { nil } }
    }

    private func node(_ card: WidgetCard, _ key: String) -> WidgetNode? { card.tree.nodes.first { ($0.type == .button ? $0.action : $0.name) == key } }

    @Test func aReminderAddedShowsACompactCardWithTheRepeatChoiceAndUndoEachNamingTheTool() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let reply = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Call the vet", when: "tomorrow 3pm"))
        #expect(reply.contains("card with this result is shown"))
        let card = try #require(cards(h).first)
        #expect(card.tree.root.type == .callout && card.tree.root.text == "Reminder set: Call the vet" && card.tree.isCompact && card.fallback.hasPrefix("Reminder set: Call the vet\nNext:"))
        let choice = try #require(node(card, "repeats"))
        #expect(choice.items?.map(\.title) == ["once", "daily", "weekdays", "weekly"] && choice.value == 0)
        #expect(choice.run == WidgetAction(tool: "schedule", args: ["action": "edit", "id": "rm_1", "repeats": .text(WidgetAction.valueToken)]))
        #expect(node(card, "power") == nil, "a reminder has no on and off: cancel ends it")
        #expect(node(card, "undo")?.run == WidgetAction(tool: "schedule", args: ["action": "cancel", "id": "rm_1"]) && node(card, "undo")?.to != nil)
        #expect(node(card, "edit")?.run == nil && node(card, "edit")?.payload == ["id": "rm_1"], "Edit hands the change to Rick")
    }

    @Test func aRepeatingReminderPicksNoSegmentAndAFollowUpHasNoCard() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Stretch", when: "tomorrow 3pm", repeats: .weekdays))
        #expect(try #require(cards(h).first).tree.nodes.first { $0.name == "repeats" }?.value == nil, "the entry says it repeats, not which way")
        _ = try await tool(h, service, taskID: "t1").call(arguments: args(.add, does: .follow_up, when: "tomorrow 9am", note: "Ask how it went"))
        #expect(cards(h).count == 1)
    }

    @Test func editAndCancelEachLeaveTheCardTrueToWhatHappened() async throws {
        let h = Harness([.allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "every hour", next: [h.system.now().addingTimeInterval(3600)], repeats: true)]
        let schedule = tool(h, service, words: "change my stretch reminder")
        _ = try await schedule.call(arguments: args(.edit, title: "Stretch legs", id: "rm_1"))
        _ = try await schedule.call(arguments: args(.cancel, id: "rm_1"))
        let shown = cards(h)
        #expect(shown.count == 2)
        #expect(shown[0].tree.root.text == "Updated: Stretch legs" && node(shown[0], "undo") == nil && node(shown[0], "repeats")?.value == nil)
        #expect(shown[1].tree.root.text == "Cancelled: Stretch legs" && shown[1].tree.nodes.allSatisfy { $0.run == nil })
    }

    @Test func tappingTheCardsPartsRunsScheduleThroughTheGateAndUndoCancels() async throws {
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        let (system, approver, undo) = (h.system, h.approver, h.undo)
        let actions = CardActions { trace in [ScheduleTool(service: service, approver: approver, trace: trace, calendar: system.calendar, now: system.now, userWords: "", undo: undo, taskID: nil, caller: "chat")] }
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "Call the vet", when: "tomorrow 3pm"))
        let card = try #require(cards(h).first)
        let pick = try #require(card.run("repeats", value: "daily"))
        let picked = await actions.run(pick.action, origin: .cardTap)
        #expect(picked.step.status == .done && service.changes == [ScheduleEdit(repeats: "daily")] && picked.card?.tree.root.text == "Updated: Call the vet")
        let undone = await actions.run(try #require(card.run("undo")).action, origin: .cardTap)
        #expect(undone.step.status == .done && service.cancelled == ["rm_1"] && undone.card?.tree.root.text == "Cancelled: Call the vet")
        #expect(h.presenter.asked.isEmpty, "the person's own taps on a reminder they can undo raise no card")
    }

    @Test func aBareCancelOutsideATapStillAsks() async throws {
        let h = Harness([.allowOnce], journal: true)
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_2", kind: .remind, title: "Stretch", summary: "", next: [])]
        _ = try await tool(h, service, words: "").call(arguments: args(.cancel, id: "rm_2"))
        #expect(h.presenter.asked.count == 1 && service.cancelled == ["rm_2"])
    }

    @Test func switchingToOnceIsARepeatOfOnceAndAskedLikeAnyEdit() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let service = FakeScheduling()
        service.entries = [ScheduleEntry(id: "rm_1", kind: .remind, title: "Stretch", summary: "daily", next: [], repeats: true)]
        let reply = try await tool(h, service, words: "once only").call(arguments: args(.edit, repeats: .once, id: "rm_1"))
        #expect(reply.hasPrefix("Reminder rm_1 updated") && service.changes == [ScheduleEdit(repeats: "once")])
        #expect(h.presenter.asked.first?.summary.contains("Repeats: once") == true)
        _ = try await tool(h, service).call(arguments: args(.add, does: .remind, title: "x", when: "tomorrow 3pm", repeats: .once))
        #expect(service.added.last?.repeats == nil, "once on an add is no repeat")
    }

    // MARK: hostile input against the real agenda rules

    @Test func hostileTitlesTimesAndNumbersNeverStoreAnythingUnbounded() async throws {
        let h = Harness(Array(repeating: .allowOnce, count: 2_000), journal: true)
        defer { h.cleanUp() }
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer), now = h.system.now, zone = h.system.calendar.timeZone
        let service = AgendaBacked(agenda: agenda, now: now, zone: { zone })
        let schedule = tool(h, service, words: "remind me to schedule it")
        let whens = ["tomorrow 9am", "in 2 hours", "2026-11-14T09:00", "NaN", "inf", "1e999", "9999999999999", "-99999999999", "0000-00-00", "2026-02-30T25:61", "in \(Int.max) hours", "in -5 minutes", "yesterday",
                     "in 100000000 years", String(repeating: "9", count: 10_000)] + hostile
        for does in [ScheduleDoes.remind, .follow_up] {
            for text in hostile { _ = try? await schedule.call(arguments: args(.add, does: does, title: text, when: "in 2 hours", note: text)) }
            for when in whens {
                for repeats in [ScheduleRepeat.once, .daily, .weekdays, .weekly, .interval] {
                    _ = try? await schedule.call(arguments: args(.add, does: does, title: "t", when: when, repeats: repeats, days: when, every: when, note: "n"))
                }
            }
        }
        for action in [ScheduleAction.list, .cancel, .edit] {
            for text in hostile { _ = try? await schedule.call(arguments: args(action, title: text, when: text, repeats: .interval, days: text, every: text, note: text, id: text)) }
        }
        let stored = try await agenda.list(Set(AgendaKind.allCases), includeEnded: true)
        #expect(!stored.isEmpty, "the ordinary requests among them were stored")
        #expect(stored.allSatisfy { $0.title.count <= AgendaStore.maxTitle && $0.note.count <= 4_000 }, "stored text is bounded")
        #expect(stored.allSatisfy { $0.kind != .followUp }, "a device that keeps no follow-ups stores none")
        for item in stored { if case .every(let seconds) = item.cadence { #expect((60...31_622_400).contains(seconds), "interval \(seconds)") } }
        #expect(try await agenda.due(at: .distantFuture, limit: 50).count <= 50)
    }
}
