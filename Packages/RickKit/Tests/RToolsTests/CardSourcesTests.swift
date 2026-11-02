import Foundation
import os
import Testing
@testable import RChat
@testable import RTools

private let granted: @Sendable (Access) -> Grant = { _ in .granted }
private let denied: @Sendable (Access) -> Grant = { $0 == .calendar ? .notAsked : .denied }

@MainActor
struct CardSourcesTests {
    private func sources(_ h: Harness, grant: @escaping @Sendable (Access) -> Grant = granted, tasks: (any TaskStoring)? = nil) -> CardSources {
        CardSources(h.system, tasks: tasks, grant: grant)
    }

    private func folder(_ h: Harness, _ path: String, files: Int) throws -> URL {
        let url = h.home.appending(path: path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for index in 0..<files {
            let file = url.appending(path: "file\(index).txt")
            try Data("x".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: testNow().addingTimeInterval(Double(index))], ofItemAtPath: file.path)
        }
        return url
    }

    @Test func calendarShowsTheNextEventsOnlyWhenTheGrantIsAlreadyMade() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let now = testNow()
        await h.events.seed(events: [EventItem(id: "past", title: "Over", start: now.addingTimeInterval(-7_200), end: now.addingTimeInterval(-3_600)),
                                     EventItem(id: "b", title: "Budget review", start: now.addingTimeInterval(7_200), end: now.addingTimeInterval(9_000), location: "Room 4"),
                                     EventItem(id: "a", title: "Standup", start: now.addingTimeInterval(600), end: now.addingTimeInterval(1_800))])
        let shown = try #require(await sources(h).read(WidgetSource(.calendar)))
        #expect(shown.items.map(\.title) == ["Standup", "Budget review"] && shown.total == 2 && shown.items[1].detail?.contains("Room 4") == true)
        #expect(await sources(h, grant: denied).read(WidgetSource(.calendar)) == nil)
        #expect(await h.events.calls == ["events"])
    }

    @Test func remindersShowOpenOnesWithADueDateSoonestFirstAndNeverWithoutTheGrant() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let now = testNow()
        await h.events.seed(reminders: [ReminderItem(id: "1", title: "Later", due: now.addingTimeInterval(9_000)), ReminderItem(id: "2", title: "No date"),
                                        ReminderItem(id: "3", title: "Overdue", due: now.addingTimeInterval(-900)), ReminderItem(id: "4", title: "Done", due: now, done: true)])
        let shown = try #require(await sources(h).read(WidgetSource(.reminders)))
        #expect(shown.items.map(\.title) == ["Overdue", "Later"])
        #expect(await sources(h, grant: denied).read(WidgetSource(.reminders)) == nil)
        #expect(await h.events.calls == ["reminders"])
    }

    @Test func filesShowTheNewestFirstClipAndCountTheRest() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try folder(h, "Rick/Reports", files: WidgetLimits.sourceItems + 5)
        let shown = try #require(await sources(h).read(WidgetSource(.files, target: "~/Rick/Reports")))
        #expect(shown.items.count == WidgetLimits.sourceItems && shown.total == WidgetLimits.sourceItems + 5)
        #expect(shown.items.first?.title == "file24.txt")
        #expect(await sources(h).read(WidgetSource(.files, target: "~/Rick/Missing")) == nil)
        let empty = try folder(h, "Rick/Empty", files: 0)
        #expect(try #require(await sources(h).read(WidgetSource(.files, target: empty.path))).total == 0)
    }

    @Test func aFilesListCannotShowWhatTheFilesToolWouldNotReadOrWhatThePersonDidNotName() throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try folder(h, ".ssh", files: 1)
        _ = try folder(h, "Documents/Taxes", files: 1)
        _ = try folder(h, "Rick/Reports", files: 1)
        func vet(_ target: String, words: String = "") throws {
            let tree = try WidgetTree(json: #"{"type":"list","source":{"kind":"files","target":"\#(target)"}}"#)
            try sources(h).vet(tree, userWords: words)
        }
        try vet("~/Rick/Reports")
        #expect(throws: Error.self) { try vet("~/.ssh", words: "show ~/.ssh") }
        #expect(throws: WidgetError.self) { try vet("~/Documents/Taxes") }
        try vet("~/Documents/Taxes", words: "what is new in ~/Documents/Taxes?")
        #expect(throws: WidgetError.self) { try vet("~/Rick/../Documents/Taxes") }
    }

    @Test func aRefreshNeverTouchesAFolderMacOSAsksAboutUntilAReadWithThePersonPresentHasSucceeded() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        _ = try folder(h, "Downloads/New", files: 2)
        let source = WidgetSource(.files, target: "~/Downloads/New"), live = sources(h)
        #expect(await live.read(source) == nil)
        #expect(await live.read(source, opening: true)?.total == 2)
        #expect(await live.read(source)?.total == 2)
        #expect(await sources(h).read(source) == nil)
    }

    @Test func aTaskShowsItsStatusAndProgressAndAnUnknownOneIsNotAvailable() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tasks = FakeTaskStore()
        await tasks.put(TaskRecord(id: "t1", goal: "Tidy the Downloads folder", status: .running, progress: "Moved 4 of 9 files"))
        let live = sources(h, tasks: tasks)
        let shown = try #require(await live.read(WidgetSource(.task, target: "t1")))
        #expect(shown.items == [.init(title: "Tidy the Downloads folder", detail: "running: Moved 4 of 9 files")])
        #expect(await live.read(WidgetSource(.task, target: "nope")) == nil)
        #expect(await live.read(WidgetSource(.task)) == nil)
        #expect(await sources(h).read(WidgetSource(.task, target: "t1")) == nil)
    }

    @Test func aCardOnScreenReadsRightAwayThenBacksOffAndStartsOverWhenSomethingChanges() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [EventItem(id: "a", title: "Standup", start: testNow().addingTimeInterval(600), end: testNow().addingTimeInterval(1_800))])
        let live = sources(h), naps = OSAllocatedUnfairLock(initialState: [Duration]())
        let tree = try WidgetTree(json: #"{"type":"list","source":{"kind":"calendar"}}"#)
        var shown: [WidgetTree] = []
        await live.keepFresh(tree, sleep: { nap in
            let count = naps.withLock { $0.append(nap); return $0.count }
            if count == 3 { await h.events.seed(events: [EventItem(id: "b", title: "Budget", start: testNow().addingTimeInterval(60), end: testNow().addingTimeInterval(900))]) }
            if count == 5 { throw CancellationError() }
        }, show: { shown.append($0) })
        #expect(naps.withLock { $0 } == [.seconds(15), .seconds(30), .seconds(60), .seconds(15), .seconds(30)])
        #expect(shown.map { $0.root.items?.first?.title } == ["Standup", "Budget"])
        #expect(await h.events.calls.count == 5)
    }

    @Test func aCardWithoutSourcesOrWithoutAGrantReadsNothingAndKeepsItsSnapshot() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let plain = try WidgetTree(json: #"{"type":"text","text":"Hi"}"#), bound = try WidgetTree(json: #"{"type":"list","source":{"kind":"calendar"}}"#)
        var shown = 0
        await sources(h, grant: denied).keepFresh(plain, sleep: { _ in throw CancellationError() }, show: { _ in shown += 1 })
        await sources(h, grant: denied).keepFresh(bound, sleep: { _ in throw CancellationError() }, show: { _ in shown += 1 })
        #expect(shown == 0)
        #expect(await h.events.calls.isEmpty)
    }

    @Test func theFirstReadWaitsOutWhatIsLeftOfTheMinimumGapAfterASnapshot() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tree = try WidgetTree(json: #"{"type":"list","items":[],"source":{"kind":"calendar","asOf":0}}"#)
        let fresh = await tree.filled(at: testNow().addingTimeInterval(-5)) { _ in SourceReading(items: [], total: 0) }.tree
        let naps = OSAllocatedUnfairLock(initialState: [Duration]())
        await sources(h).keepFresh(fresh, sleep: { nap in naps.withLock { $0.append(nap) }; throw CancellationError() }, show: { _ in })
        #expect(naps.withLock { $0 } == [.seconds(10)])
    }

    @Test func paceDoublesWhileNothingChangesStopsAtTheLongestAndResetsOnAChange() {
        var pace = RefreshPace()
        #expect((0..<7).map { _ in pace.next(changed: false) } == [30, 60, 120, 240, 300, 300, 300].map(Duration.seconds))
        #expect(pace.next(changed: true) == RefreshPace.first)
    }
}
