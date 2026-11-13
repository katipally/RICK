import Foundation
import Testing
@testable import RHome

private var fm: FileManager { .default }

private func sandbox() throws -> URL {
    let folder = fm.temporaryDirectory.appendingPathComponent("rick-wipe-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func write(_ url: URL, _ text: String = "x") throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func filledHome(in sandbox: URL) throws -> RickHome {
    let home = RickHome(root: sandbox.appendingPathComponent("home/.rick", isDirectory: true))
    try home.prepare()
    for file in [home.settings, home.mcp, home.database, home.attachments.appendingPathComponent("a.png"), home.logFile, home.history.appendingPathComponent("h.jsonl"),
                 home.memory.appendingPathComponent("m.md"), home.browser.appendingPathComponent("profile/Cookies"), home.undo.appendingPathComponent("u_1.json"),
                 home.skills.appendingPathComponent("s/SKILL.md"), home.run.appendingPathComponent("engine.sock"), home.root.appendingPathComponent(".hidden")] {
        try write(file)
    }
    return home
}

@Test func erasingEmptiesTheHomeFolderAndKeepsTheFolder() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let home = try filledHome(in: box)
    let neighbor = box.appendingPathComponent("home/Documents/keep.txt")
    try write(neighbor)
    let report = try DataWipe.erase(home, userHome: box.appendingPathComponent("home"))
    #expect(report.isComplete)
    #expect(Set(report.removed).isSuperset(of: ["settings.json", "mcp.json", "data", "logs", "history", "memory", "browser", "undo", "skills", "run", ".hidden"]))
    #expect(try fm.contentsOfDirectory(atPath: home.root.path).isEmpty)
    #expect(fm.fileExists(atPath: neighbor.path))
}

@Test func symbolicLinksAreUnlinkedAndNeverFollowed() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let home = try filledHome(in: box)
    let outside = box.appendingPathComponent("outside", isDirectory: true)
    try write(outside.appendingPathComponent("precious.txt"))
    try write(outside.appendingPathComponent("other/deep.txt"))
    try fm.removeItem(at: home.browser)
    try fm.createSymbolicLink(at: home.browser, withDestinationURL: outside)
    try fm.createSymbolicLink(at: home.logs.appendingPathComponent("link"), withDestinationURL: outside.appendingPathComponent("other"))
    try fm.createSymbolicLink(at: home.root.appendingPathComponent("file-link"), withDestinationURL: outside.appendingPathComponent("precious.txt"))
    _ = try DataWipe.erase(home, userHome: box.appendingPathComponent("home"))
    #expect(try fm.contentsOfDirectory(atPath: home.root.path).isEmpty)
    #expect(try String(contentsOf: outside.appendingPathComponent("precious.txt"), encoding: .utf8) == "x")
    #expect(fm.fileExists(atPath: outside.appendingPathComponent("other/deep.txt").path))
}

@Test func aHomeFolderThatIsItselfALinkEmptiesItsTargetAndKeepsTheLink() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let real = try filledHome(in: box)
    let link = RickHome(root: box.appendingPathComponent("home/dotrick", isDirectory: true))
    try fm.createSymbolicLink(at: link.root, withDestinationURL: real.root)
    let report = try DataWipe.erase(link, userHome: box.appendingPathComponent("home"))
    #expect(report.isComplete && !report.removed.isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: real.root.path).isEmpty)
    #expect((try? fm.destinationOfSymbolicLink(atPath: link.root.path)) != nil)
}

@Test func foldersThatAreNotRicksOwnAreRefusedAndLeftAlone() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let userHome = box.appendingPathComponent("home", isDirectory: true)
    try write(userHome.appendingPathComponent("Documents/essay.txt"))
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(RickHome(root: userHome), userHome: userHome) }
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(RickHome(root: box), userHome: userHome) }
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(RickHome(root: URL(fileURLWithPath: "/")), userHome: userHome) }
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(RickHome(root: URL(fileURLWithPath: "/Users")), userHome: userHome) }
    let stray = RickHome(root: userHome.appendingPathComponent("Documents", isDirectory: true))
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(stray, userHome: userHome) }
    #expect(fm.fileExists(atPath: userHome.appendingPathComponent("Documents/essay.txt").path))
}

@Test func aFolderWithOnlyADataDirectoryIsRefused() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let userHome = box.appendingPathComponent("home", isDirectory: true)
    let project = RickHome(root: userHome.appendingPathComponent("project", isDirectory: true))
    try write(project.data.appendingPathComponent("export.csv"))
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(project, userHome: userHome) }
    #expect(fm.fileExists(atPath: project.data.appendingPathComponent("export.csv").path))
    try write(project.settings, "{}")
    #expect(try DataWipe.erase(project, userHome: userHome).isComplete)
}

@Test func theHomeGuardIgnoresLetterCase() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let userHome = box.appendingPathComponent("home", isDirectory: true)
    try write(userHome.appendingPathComponent("settings.json"))
    let shouting = URL(fileURLWithPath: userHome.path.uppercased(), isDirectory: true)
    #expect(throws: DataWipe.Refusal.self) { try DataWipe.erase(RickHome(root: shouting), userHome: userHome) }
    #expect(fm.fileExists(atPath: userHome.appendingPathComponent("settings.json").path))
}

@Test func aMissingOrEmptyHomeIsNothingToDelete() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let missing = RickHome(root: box.appendingPathComponent("home/.rick", isDirectory: true))
    #expect(try DataWipe.erase(missing, userHome: box.appendingPathComponent("home")) == DataWipe.Report())
    try fm.createDirectory(at: missing.root, withIntermediateDirectories: true)
    #expect(try DataWipe.erase(missing, userHome: box.appendingPathComponent("home")) == DataWipe.Report())
}

@Test func theLegacyDatabaseGoesButNothingElseInItsFolder() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let home = try filledHome(in: box)
    let legacy = box.appendingPathComponent("Application Support/Rick", isDirectory: true)
    for name in ["rick.sqlite", "rick.sqlite-wal", "rick.sqlite-shm", "Skills/old/SKILL.md", "notes.txt"] { try write(legacy.appendingPathComponent(name)) }
    let report = try DataWipe.erase(home, legacy: legacy, userHome: box.appendingPathComponent("home"))
    #expect(report.removed.filter { $0.hasPrefix("Application Support/Rick/") }.count == 3)
    #expect(try Set(fm.contentsOfDirectory(atPath: legacy.path)) == ["Skills", "notes.txt"])
}

@Test func usageIsCountedPerCategoryAndLinksAddNothing() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let home = RickHome(root: box.appendingPathComponent("home/.rick", isDirectory: true))
    try home.prepare()
    let outside = box.appendingPathComponent("outside/huge.bin")
    try write(outside, String(repeating: "z", count: 200_000))
    try write(home.database, String(repeating: "d", count: 10_000))
    try write(home.attachments.appendingPathComponent("a.png"), String(repeating: "a", count: 20_000))
    try write(home.logFile, "log")
    try write(home.undo.appendingPathComponent("u.bin"), "undo")
    try write(home.memory.appendingPathComponent("m.md"), "memory")
    try write(home.meetings.appendingPathComponent("m1/me.m4a"), "audio")
    try fm.createSymbolicLink(at: home.browser, withDestinationURL: outside.deletingLastPathComponent())
    let usage = StorageUsage.measure(home)
    #expect(usage[.database] >= 10_000 && usage[.database] < 200_000)
    #expect(usage[.attachments] >= 20_000 && usage[.attachments] < 200_000)
    #expect(usage[.logs] > 0 && usage[.undo] > 0 && usage[.other] > 0)
    #expect(usage[.browser] == 0)
    #expect(usage[.meetings] > 0)
    #expect(usage.total == StorageUsage.Category.allCases.reduce(0) { $0 + usage[$1] })
    #expect(StorageUsage.measure(RickHome(root: box.appendingPathComponent("nothing"))).total == 0)
}

@Test func theOldTimelineFolderIsNotCountedInStorage() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let home = RickHome(root: box.appendingPathComponent("home/.rick", isDirectory: true))
    try home.prepare()
    try write(home.root.appendingPathComponent("timeline/shots/a.png"), String(repeating: "x", count: 50_000))
    #expect(LegacyTimelineData.byteCount(in: home) > 0)
    #expect(StorageUsage.measure(home)[.other] == 0)
}

@Test func onlyTheNewestDiagnosticReportsAreKept() throws {
    let box = try sandbox()
    defer { try? fm.removeItem(at: box) }
    let reports = DiagnosticReports(directory: box.appendingPathComponent("diagnostics"), keep: 3)
    var saved: [URL] = []
    for n in 0..<5 {
        let url = try reports.save(Data("{\"n\":\(n)}".utf8), at: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(n))], ofItemAtPath: url.path)
        saved.append(url)
    }
    #expect(reports.files().map(\.lastPathComponent) == saved.suffix(3).reversed().map(\.lastPathComponent))
    #expect(reports.files().count == 3)
    let same = try reports.save(Data("{}".utf8), at: Date(timeIntervalSince1970: 1_700_000_004))
    #expect(same != saved[4] && same.pathExtension == "json")
    #expect(DiagnosticReports(directory: box.appendingPathComponent("none")).files().isEmpty)
}
