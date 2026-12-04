import Foundation
import os
import RStore
import Testing
@testable import REngine

private let utc = TimeZone(identifier: "UTC")!
private let noon = try! Date("2026-12-02T12:00:00Z", strategy: .iso8601)

private func beat(_ text: String) -> RoutineFile {
    guard case .success(let file) = RoutineFile.parse(text, fileName: "HEARTBEAT.md", kind: .heartbeat) else { fatalError("bad fixture") }
    return file
}

private let tasks = """
---
every: 30m
active: "08:00-22:00"
tasks:
  - name: inbox
    every: 30m
    prompt: Check mail.
  - name: calendar
    every: 2h
    prompt: Look at the calendar.
---
Keep alerts short.
"""

private func heartbeat(_ file: RoutineFile?, last: [String: Date] = [:], quiet: RunSkip? = nil) -> Heartbeat {
    Heartbeat(load: { if let file { return file }; throw RoutineError("missing") }, lastRun: { last[$0] }, quiet: { quiet })
}

struct HeartbeatTests {
    @Test func aTaskThatNeverRanIsDueAndOneRunLessThanItsIntervalAgoIsNot() async {
        let file = beat(tasks)
        let hb = heartbeat(file, last: ["inbox": noon.addingTimeInterval(-1_900), "calendar": noon.addingTimeInterval(-600)])
        let due = await hb.due(file.heartbeat!, now: noon)
        #expect(due.map(\.name) == ["inbox"])
        let all = await heartbeat(file).due(file.heartbeat!, now: noon)
        #expect(all.map(\.name) == ["inbox", "calendar"])
    }

    @Test func aSlotArrivingASecondsEarlyStillCountsAsDue() async {
        let file = beat(tasks)
        let due = await heartbeat(file, last: ["inbox": noon.addingTimeInterval(-1_790), "calendar": noon]).due(file.heartbeat!, now: noon)
        #expect(due.map(\.name) == ["inbox"])
    }

    @Test func nothingDueMeansAQuietSlotAndNoModelRun() async {
        let file = beat(tasks)
        let recent = ["inbox": noon.addingTimeInterval(-60), "calendar": noon.addingTimeInterval(-60)]
        let decision = await heartbeat(file, last: recent).decide(now: noon, in: utc)
        guard case .quiet = decision else { Issue.record("expected quiet, got \(decision)"); return }
    }

    @Test func aDueSlotRunsWithTheDueTasksAndTheStandingBodyAndNamesThemForMarking() async {
        let file = beat(tasks)
        let decision = await heartbeat(file, last: ["calendar": noon.addingTimeInterval(-60)]).decide(now: noon, in: utc)
        guard case .run(let run) = decision else { Issue.record("expected run, got \(decision)"); return }
        #expect(run.due == ["inbox"])
        #expect(run.prompt.contains("- inbox: Check mail.") && !run.prompt.contains("calendar") && run.prompt.contains("Keep alerts short.") && run.prompt.contains("HEARTBEAT_OK"))
    }

    @Test func outsideTheActiveWindowAndInQuietHoursTheSlotIsSkippedNotRun() async {
        let file = beat(tasks)
        let night = try! Date("2026-12-02T23:30:00Z", strategy: .iso8601)
        guard case .skip(let why, _) = await heartbeat(file).decide(now: night, in: utc) else { Issue.record("expected skip"); return }
        #expect(why == .quietHours)
        guard case .skip = await heartbeat(file, quiet: .quietHours).decide(now: noon, in: utc) else { Issue.record("expected skip"); return }
    }

    @Test func aWindowThatWrapsMidnightAndAnotherZoneAreRespected() async {
        let wrapped = beat(tasks.replacingOccurrences(of: "08:00-22:00", with: "22:00-06:00"))
        let late = try! Date("2026-12-02T23:30:00Z", strategy: .iso8601)
        guard case .run = await heartbeat(wrapped).decide(now: late, in: utc) else { Issue.record("expected run"); return }
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        #expect(Heartbeat.minute(of: noon, in: berlin) == 13 * 60)
    }

    @Test func aChecklistOnlyFileRunsEverySlotAndAnEmptyOneNeverDoes() async {
        let list = beat("---\nevery: 30m\n---\n- Check the build.\n")
        guard case .run(let run) = await heartbeat(list).decide(now: noon, in: utc) else { Issue.record("expected run"); return }
        #expect(run.due.isEmpty && run.prompt.contains("Checklist:") && run.prompt.contains("Check the build."))
        let empty = beat("---\nevery: 30m\n---\n# Heartbeat\n\n")
        guard case .quiet = await heartbeat(empty).decide(now: noon, in: utc) else { Issue.record("expected quiet"); return }
    }

    @Test func aMissingOrBrokenFileIsQuietNotACrash() async {
        guard case .quiet = await heartbeat(nil).decide(now: noon, in: utc) else { Issue.record("expected quiet"); return }
    }

    @Test func theWakeIsTheFirstSlotWhereATaskIsDueMovedIntoTheActiveHours() async {
        let file = beat(tasks)
        let recent = ["inbox": noon, "calendar": noon]
        let wake = await heartbeat(file, last: recent).wake(after: noon, nextAt: noon.addingTimeInterval(1_800), every: 1_800, zone: utc)
        #expect(wake == noon.addingTimeInterval(1_800))
        let night = try! Date("2026-12-02T22:30:00Z", strategy: .iso8601)
        let next = await heartbeat(file).wake(after: night, nextAt: night.addingTimeInterval(1_800), every: 1_800, zone: utc)
        #expect(next == (try! Date("2026-12-03T08:00:00Z", strategy: .iso8601)))
    }

    @Test func noWakeForAnEmptyFileOrATaskThatIsNotDueWithinAWeek() async {
        let empty = beat("---\nevery: 30m\n---\n")
        #expect(await heartbeat(empty).wake(after: noon, nextAt: noon.addingTimeInterval(1_800), every: 1_800, zone: utc) == nil)
        let weekly = beat(tasks.replacingOccurrences(of: "every: 2h", with: "every: 7d").replacingOccurrences(of: "name: inbox\n    every: 30m", with: "name: inbox\n    every: 7d"))
        let recent = ["inbox": noon, "calendar": noon]
        #expect(await heartbeat(weekly, last: recent).wake(after: noon, nextAt: noon.addingTimeInterval(1_800), every: 1_800, zone: utc) == nil)
    }
}
