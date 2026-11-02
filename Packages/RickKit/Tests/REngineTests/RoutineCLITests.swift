import Foundation
import RChat
import RHome
import RStore
import Testing
@testable import RCLI
@testable import REngine

private let start = try! Date("2026-11-02T07:59:00Z", strategy: .iso8601)

@MainActor private func rick(_ rig: Rig, _ args: [String]) async -> (Int32, Capture) {
    let capture = Capture()
    let (interrupts, _) = AsyncStream<Void>.makeStream()
    let env = CLIEnvironment(home: rig.home, out: { capture.write(out: $0) }, err: { capture.write(err: $0) }, readLine: { nil }, interactive: false, width: nil, color: false,
                             surface: "cli:test", launchApp: { false }, appRunning: { true }, interrupts: interrupts, socketPath: rig.path)
    return (await RickCLI.main(args, env: env), capture)
}

@Test @MainActor func routinesAreAddedListedSwitchedAndRemovedFromTheCommandLine() async throws {
    let time = TestTime(start), rig = try Rig(time: time)
    _ = await rig.engine.makeScheduler()
    var (code, io) = await rick(rig, ["routines"])
    #expect(code == 0 && io.out.hasPrefix("No routines."))
    (code, io) = await rick(rig, ["routines", "add", "Morning", "Read my calendar", "--at", "08:00", "--days", "weekdays", "--zone", "UTC"])
    #expect(code == 0 && io.out.hasPrefix("added r_"))
    (code, io) = await rick(rig, ["routines", "add", "Budget", "Check the sheet", "--every", "1h", "--watch", "/tmp/budget.csv", "--missed", "skip", "--json"])
    #expect(code == 0)
    let json = try #require(try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as? [String: Any])
    #expect(json["name"] as? String == "Budget" && json["missed"] as? String == "skip" && json["enabled"] as? Bool == true)
    (code, io) = await rick(rig, ["routines", "list", "--json"])
    let all = try #require(try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as? [[String: Any]])
    #expect(code == 0)
    #expect(Set(all.compactMap { $0["name"] as? String }) == ["Morning", "Budget"])
    (code, io) = await rick(rig, ["routines"])
    #expect(code == 0 && io.out.contains("Morning") && io.out.contains("Weekdays at") && io.out.contains("Budget") && io.out.contains("changes") && io.out.contains("never"))
    let id = try #require(all.first { $0["name"] as? String == "Morning" }?["id"] as? String)
    (code, io) = await rick(rig, ["routines", "off", id])
    #expect(code == 0)
    (code, io) = await rick(rig, ["routines"])
    #expect(io.out.contains("(off)"))
    (code, io) = await rick(rig, ["routines", "rm", id])
    #expect(code == 0)
    (code, io) = await rick(rig, ["routines", "rm", id])
    #expect(code == 2 && io.err.contains("No routine"))
    await rig.stop()
}

@Test @MainActor func badRoutineArgumentsAreUsageErrorsBeforeAnythingIsSent() async throws {
    let rig = try Rig(time: TestTime(start))
    for args in [["routines", "add"], ["routines", "add", "Only a name"], ["routines", "add", "N", "P"], ["routines", "add", "N", "P", "--every", "30m", "--at", "08:00"],
                 ["routines", "add", "N", "P", "--every", "5s"], ["routines", "add", "N", "P", "--at", "25:00"], ["routines", "add", "N", "P", "--days", "mon"],
                 ["routines", "add", "N", "P", "--every", "1h", "--zone", "Nowhere/City"], ["routines", "add", "N", "P", "--every", "1h", "--missed", "maybe"],
                 ["routines", "add", "N", "P", "--once", "yesterday"], ["routines", "on"], ["routines", "bogus"], ["waits", "cancel"], ["waits", "bogus"]] {
        let (code, io) = await rick(rig, args)
        #expect(code == 2, "\(args) exited \(code): \(io.err)")
    }
    #expect(try await rig.host.routines?.list().isEmpty == true)
    await rig.stop()
}

@Test @MainActor func aOneOffTimeTakesTheZoneItIsGivenAndRunsAreListed() async throws {
    let time = TestTime(start), rig = try Rig(time: time)
    let scheduler = await rig.engine.makeScheduler()
    rig.script("This is a scheduled routine", say("Done."))
    var (code, io) = await rick(rig, ["routines", "add", "Once", "Say hi", "--once", "2026-11-02T18:00", "--zone", "Asia/Tokyo", "--json"])
    #expect(code == 0)
    let routine = try #require(try await rig.host.routines?.list().first)
    #expect(routine.nextAt == (try Date("2026-11-02T18:00:00+09:00", strategy: .iso8601)))
    (code, io) = await rick(rig, ["routines", "run", routine.id])
    #expect(code == 0)
    _ = scheduler
    #expect(await waitUntil { (try? await rig.host.routines?.runs(of: routine.id).first?.taskStatus) == .completed })
    (code, io) = await rick(rig, ["routines", "runs", routine.id])
    #expect(code == 0 && io.out.contains("completed"))
    (code, io) = await rick(rig, ["routines", "runs", routine.id, "--json"])
    #expect(code == 0 && io.out.contains("\"kind\" : \"ran\"") || io.out.contains("\"kind\":\"ran\""))
    await rig.stop()
}

@Test @MainActor func waitsListAndCancelAndAnEmptyListSaysSo() async throws {
    let rig = try Rig(time: TestTime(start))
    var (code, io) = await rick(rig, ["waits"])
    #expect(code == 0 && io.out == "Nothing is waiting.\n")
    let task = try await rig.store.create(TaskRecord(origin: "cli", goal: "g"), events: [.taskCreated(goal: "g", origin: "cli")])
    _ = try await rig.store.update(task.id) { $0.status = .waiting; return [] }
    let wait = try #require(try await rig.host.waits?.add(task: task.id, kind: "fileExists", spec: "{}", summary: "report.pdf to exist", deadline: start.addingTimeInterval(3600), checkEvery: 5, now: start))
    (code, io) = await rick(rig, ["waits"])
    #expect(code == 0 && io.out.contains(wait.id) && io.out.contains("pending") && io.out.contains("report.pdf to exist"))
    (code, io) = await rick(rig, ["waits", "list", "--json"])
    #expect(code == 0 && io.out.contains(wait.id))
    (code, io) = await rick(rig, ["waits", "cancel", wait.id])
    #expect(code == 0 && io.out == "cancelled \(wait.id)\n")
    (code, io) = await rick(rig, ["waits", "cancel", wait.id])
    #expect(code == 2)
    (code, io) = await rick(rig, ["waits", "cancel", "w_missing"])
    #expect(code == 2 || code == 1)
    await rig.stop()
}

@Test @MainActor func withoutRoutinesInTheHostTheCommandsSayTheyAreUnavailable() async throws {
    let rig = try Rig()
    let (code, io) = await rick(rig, ["routines"])
    #expect(code == 2 && io.err.contains("not available"))
    await rig.stop()
}
