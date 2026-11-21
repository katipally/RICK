import Foundation
import RChat
import Testing
@testable import RComputer


// MARK: Procedure

@Test func secretAndUncapturedTextNeverReachTheProcedure() throws {
    let key = "sk-abcdefghijklmnop1234567890"
    let procedure = DemoProcedure(from: [
        DemoStep(id: 1, kind: .secret(app: "Safari", field: "Password")),
        DemoStep(id: 2, kind: .uncaptured(app: "Safari", field: "Search")),
        DemoStep(id: 3, kind: .type(app: "Notes", text: key, field: "Body")),
        DemoStep(id: 4, kind: .type(app: "Notes", text: "hello", field: "Body")),
        DemoStep(id: 5, kind: .visit(app: "Safari", url: "https://example.com")),
    ])
    #expect(procedure.steps.count == 4, "a page address is context and is not played back")
    for index in 0..<3 { guard case .handoff = procedure.steps[index] else { Issue.record("step \(index) should hand off"); continue } }
    #expect(procedure.steps[3] == .type(app: "Notes", field: "Body", text: "hello"))
    let json = try String(decoding: JSONEncoder().encode(procedure), as: UTF8.self)
    #expect(!json.contains(key))
}

@Test func keysAndUnnamedClicksBecomeStepsOrHandoffs() {
    let procedure = DemoProcedure(from: [
        DemoStep(id: 1, kind: .key(app: "Notes", combo: "⇧⌘S")), DemoStep(id: 2, kind: .key(app: "Notes", combo: "Return")), DemoStep(id: 3, kind: .key(app: "Notes", combo: "⌘€")),
        DemoStep(id: 4, kind: .click(app: "Notes", role: "button", title: "")), DemoStep(id: 5, kind: .menu(app: "Notes", path: ["File", "Save"])),
    ])
    #expect(procedure.steps[0] == .key(app: "Notes", chord: "shift+cmd+s") && procedure.steps[1] == .key(app: "Notes", chord: "return"))
    for index in [2, 3] { guard case .handoff = procedure.steps[index] else { Issue.record("step \(index) should hand off"); continue } }
    #expect(procedure.steps[4] == .menu(app: "Notes", path: ["File", "Save"]))
}

@Test func aProcedureIsSavedBesideItsSkillAndReadBack() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-procedure-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(!DemoProcedure.exists(in: folder) && DemoProcedure.load(from: folder) == nil)
    let procedure = DemoProcedure(steps: [.open(app: "Notes"), .click(app: "Notes", role: "button", title: "New Note")])
    try procedure.write(to: folder)
    #expect(DemoProcedure.exists(in: folder) && DemoProcedure.load(from: folder) == procedure)
    try Data("{".utf8).write(to: folder.appendingPathComponent(DemoProcedure.fileName))
    #expect(DemoProcedure.load(from: folder) == nil, "a damaged file is no procedure")
}

@Test func aVeryLongRecordingIsCappedAtTheRecordersLimit() {
    let demo = (1...(DemoRecorder.maxSteps + 50)).map { DemoStep(id: $0, kind: .key(app: "Notes", combo: "Tab")) }
    #expect(DemoProcedure(from: demo).steps.count == DemoRecorder.maxSteps)
}

