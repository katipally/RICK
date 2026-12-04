import Foundation
import Testing
@testable import RStore

private let routine = """
    ---
    id: r_0a1b2c3d
    name: Morning brief
    schedule: daily 08:00
    zone: Europe/Berlin
    notify: worth-it
    minutes: 10
    retries: 2
    allow:
      - files.write
    steps:
      - id: fetch
        tool: calendar
        args: {"action": "list"}
      - id: build
        run: "swift build"
        timeout: 2m
      - id: ask
        approval: Ship ${build.text}?
        when: $build.ok
    ---
    Summarize my day.
    """

private let heartbeat = """
    ---
    every: 15m
    active: 08:00-22:00
    notify: silent
    wake: false
    tasks:
      - name: inbox
        every: 1h
        prompt: Check my inbox.
    ---
    Look around and tell me only what matters.
    """

private func parsed(_ text: String, kind: RoutineFile.Kind = .routine) throws -> RoutineFile {
    try RoutineFile.parse(text, fileName: kind == .heartbeat ? "HEARTBEAT.md" : "morning-brief.md", kind: kind).get()
}

private func issues(_ text: String, kind: RoutineFile.Kind = .routine) -> [RoutineFileIssue] {
    if case .failure(let failure) = RoutineFile.parse(text, fileName: "x.md", kind: kind) { return failure.issues }
    return []
}

@Test func theExamplesRenderAndReadBackUnchanged() throws {
    for (text, kind) in [(routine, RoutineFile.Kind.routine), (heartbeat, .heartbeat)] {
        let first = try parsed(text, kind: kind)
        let again = try parsed(first.render(), kind: kind)
        #expect(again.draft == first.draft && again.steps == first.steps && again.allow == first.allow && again.heartbeat == first.heartbeat)
        #expect(again.render() == first.render())
        #expect(again.hash == FileHash.of(Data(again.text.utf8)))
    }
}

@Test func aRoutineFileCarriesEverythingItSaysAndNothingElse() throws {
    let file = try parsed(routine)
    #expect(file.id == "r_0a1b2c3d" && file.name == "Morning brief" && file.zone == "Europe/Berlin")
    #expect(file.schedule == .daily(hour: 8, minute: 0, weekdays: []))
    #expect(file.options.notify == .worthIt && file.options.minutes == 10 && file.options.retries == 2)
    #expect(file.allow == ["files.write"] && file.steps.map(\.id) == ["fetch", "build", "ask"])
    #expect(file.body == "Summarize my day." && file.hasShell && file.shellCommands == ["swift build"])
}

@Test func theHeartbeatReadsItsOwnKeys() throws {
    let file = try parsed(heartbeat, kind: .heartbeat)
    #expect(file.heartbeat?.every == 900 && file.heartbeat?.activeFrom == 480 && file.heartbeat?.activeTo == 1_320)
    #expect(file.heartbeat?.tasks == [HeartbeatSpec.Task(name: "inbox", every: 3_600, prompt: "Check my inbox.")])
    #expect(file.options.notify == .silent && !file.options.wake)
}

@Test func everyErrorNamesItsLine() {
    let cases: [(String, Int, String)] = [
        ("name: x\n---\nbody", 1, "starts with a ---"),
        ("---\nname: x\nbody", 1, "never end"),
        ("---\nname: x\nsurprise: 1\n---\nbody", 3, "Valid keys"),
        ("---\nname: x\nschedule: sometimes\n---\nbody", 3, ""),
        ("---\nname: x\nzone: Mars/Olympus\n---\nbody", 3, ""),
        ("---\nname: x\nname: y\n---\nbody", 3, ""),
        ("---\nname: x\nsteps:\n  - id: a\n    run: ls\n  - id: a\n    run: pwd\n---\nbody", 6, "twice"),
        ("---\nname: x\nsteps:\n  - id: a\n    run: ls\n    tool: files\n---\nbody", 4, "only one"),
        ("---\nname: x\nsteps:\n  - id: a\n    tool: shell\n---\nbody", 5, "run:"),
        ("---\nname: x\nsteps:\n  - id: a\n    run: ls\n    env:\n      V: $later.text\n  - id: later\n    run: ls\n---\nbody", 0, ""),
        ("---\nname: x\nallow:\n  - notatool\n---\nbody", 4, "tool and an action"),
    ]
    for (text, line, words) in cases {
        let found = issues(text)
        #expect(!found.isEmpty, "\(text)")
        if line > 0 { #expect(found.contains { $0.line == line }, "\(text) -> \(found)") }
        if !words.isEmpty { #expect(found.contains { $0.message.contains(words) }, "\(text) -> \(found)") }
    }
}

@Test func aFileReportsEveryProblemInOnePass() {
    let found = issues("---\nname: x\nschedule: sometimes\nzone: Mars/Olympus\nminutes: 0\n---\nbody")
    #expect(found.count >= 3)
}

@Test func largeAndOddFilesFailCleanlyInsteadOfCrashing() {
    #expect(!issues("---\nname: x\n---\n" + String(repeating: "p", count: RoutineFile.maxBytes)).isEmpty)
    #expect(!issues("").isEmpty)
    let crlf = "---\r\nname: x\r\nschedule: daily 08:00\r\n---\r\nbody\r\n"
    #expect(RoutineFile.parse(crlf, fileName: "x.md").isSuccessful)
}

@Test func theApprovalHashCoversStepsAndAllowancesOnly() throws {
    let base = try parsed(routine)
    let editedPrompt = try parsed(routine.replacingOccurrences(of: "Summarize my day.", with: "Summarize my week.").replacingOccurrences(of: "daily 08:00", with: "daily 09:30").replacingOccurrences(of: "Morning brief", with: "Brief"))
    #expect(editedPrompt.approvalHash == base.approvalHash && editedPrompt.hash != base.hash)
    let widened = try parsed(routine.replacingOccurrences(of: "allow:\n  - files.write", with: "allow:\n  - files.write\n  - files.read"))
    #expect(widened.approvalHash != base.approvalHash)
    let command = try parsed(routine.replacingOccurrences(of: "swift build", with: "swift test"))
    #expect(command.approvalHash != base.approvalHash)
    #expect(base.approvalHash == (try parsed(routine)).approvalHash)
}

@Test func theSummaryNeedsNoApprovalUnlessTheFileRunsShellOrAllowsTools() throws {
    let plain = try parsed("---\nname: x\nschedule: daily 08:00\n---\nbody")
    #expect(!plain.hasShell && plain.allow.isEmpty)
    let summary = plain.summary(zone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"), now: .now, needsApproval: false)
    #expect(!summary.isBroken && summary.shellCount == 0 && summary.promptPreview == "body")
    #expect(try parsed(routine).summary(zone: .gmt, locale: Locale(identifier: "en_US"), now: .now, needsApproval: true).shellCount == 1)
}

@Test func aDraftBecomesAFileWithItsId() throws {
    let draft = RoutineDraft(name: "Water plants", prompt: "Remind me to water the plants.", schedule: .every(seconds: 3_600), zone: "UTC")
    let made = RoutineFile.make(from: draft, id: "r_00000001")
    let read = try parsed(made.text)
    #expect(read.id == "r_00000001" && read.draft == draft && RoutineFile.slug("Water plants!") == "water-plants")
    #expect(RoutineFile.slug("***") == "routine")
}

private extension Result {
    var isSuccessful: Bool { if case .success = self { true } else { false } }
}
