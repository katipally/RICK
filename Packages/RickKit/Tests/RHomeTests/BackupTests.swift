import Foundation
import Testing
@testable import RHome

private var fm: FileManager { .default }

private func home() throws -> (RickHome, URL) {
    let folder = fm.temporaryDirectory.appendingPathComponent("rick-backup-\(UUID().uuidString)", isDirectory: true)
    let home = RickHome(root: folder.appendingPathComponent(".rick", isDirectory: true))
    try home.prepare()
    return (home, folder)
}

private func write(_ text: String, to url: URL) throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

/// The database closed, so a plain copy is a consistent one.
private func copyDatabase(_ home: RickHome) -> (URL) throws -> Void { { try fm.copyItem(at: home.database, to: $0) } }

private struct Full: Error {}

@Test func aBackupCopiesTheDataAndRestoringItKeepsACopyOfWhatWasThereFirst() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    let fact = home.memory.appendingPathComponent("fact.md")
    for (text, url) in [("db v1", home.database), ("settings v1", home.settings), ("fact v1", fact), ("usage v1", home.usage), ("spend v1", home.spend)] { try write(text, to: url) }
    let saved = try Backup.make(home, reason: Backup.manual, copyDatabase: copyDatabase(home))
    #expect(Backup.list(home).map(\.name) == [saved.name] && saved.reason == Backup.manual)

    for (text, url) in [("db v2", home.database), ("settings v2", home.settings), ("fact v2", fact)] { try write(text, to: url) }
    try write("journal of v2", to: URL(fileURLWithPath: home.database.path + "-wal"))
    try Backup.requestRestore(home, name: saved.name)
    #expect(try Backup.restorePending(home, copyDatabase: copyDatabase(home)) == saved.name)

    #expect(read(home.database) == "db v1" && read(home.settings) == "settings v1" && read(fact) == "fact v1" && read(home.spend) == "spend v1")
    #expect(!fm.fileExists(atPath: home.database.path + "-wal"), "the replaced database's journal does not survive into the restored one")
    let before = try #require(Backup.list(home).first(where: { $0.reason == Backup.beforeRestore }))
    let kept = home.backups.appendingPathComponent(before.name)
    #expect(read(kept.appendingPathComponent(RickHome.databaseName)) == "db v2" && read(kept.appendingPathComponent("memory/fact.md")) == "fact v2")
    #expect(try Backup.restorePending(home, copyDatabase: copyDatabase(home)) == nil, "the mark is gone once restored")
}

@Test func aPartTheBackupLacksStaysAsItIs() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try write("settings v1", to: home.settings)
    let saved = try Backup.make(home, reason: Backup.manual, copyDatabase: copyDatabase(home))
    try write("settings v2", to: home.settings)
    try write("db made later", to: home.database)
    try Backup.requestRestore(home, name: saved.name)
    try Backup.restorePending(home, copyDatabase: copyDatabase(home))
    #expect(read(home.settings) == "settings v1" && read(home.database) == "db made later")
}

@Test func aBackupThatFailsPartWayLeavesNothingBehindAndIsNeverListed() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try write("db", to: home.database)
    #expect(throws: Full.self) { try Backup.make(home, reason: Backup.daily) { _ in throw Full() } }
    #expect(try Backup.list(home).isEmpty && fm.contentsOfDirectory(atPath: home.backups.path).isEmpty)
    try fm.createDirectory(at: home.backups.appendingPathComponent("20261204-101010-daily.partial"), withIntermediateDirectories: true)
    #expect(Backup.list(home).isEmpty && Backup.isDue(home))
}

@Test func aRestoreOfAMissingBackupChangesNothingAndDropsTheMark() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try write("settings", to: home.settings)
    try "20200101-000000-manual".write(to: home.root.appendingPathComponent(Backup.pendingName), atomically: true, encoding: .utf8)
    #expect(throws: CocoaError.self) { try Backup.restorePending(home, copyDatabase: copyDatabase(home)) }
    #expect(read(home.settings) == "settings" && Backup.list(home).isEmpty)
    #expect(try Backup.restorePending(home, copyDatabase: copyDatabase(home)) == nil)
}

@Test func onlyTheNewestSevenDailyCopiesStayAndEveryOtherCopyIsKept() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try write("settings", to: home.settings)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let manual = try Backup.make(home, reason: Backup.manual, now: start, copyDatabase: copyDatabase(home))
    for day in 1...10 { try Backup.make(home, reason: Backup.daily, now: start.addingTimeInterval(Double(day) * Backup.interval), copyDatabase: copyDatabase(home)) }
    let left = Backup.list(home)
    #expect(left.filter { $0.reason == Backup.daily }.count == Backup.keptDaily && left.contains { $0.name == manual.name })
    #expect(left.first?.date == start.addingTimeInterval(10 * Backup.interval), "newest first")
    #expect(!Backup.isDue(home, now: start.addingTimeInterval(10.5 * Backup.interval)) && Backup.isDue(home, now: start.addingTimeInterval(11 * Backup.interval)))
}

@Test func twoBackupsInTheSameSecondBothStay() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try write("settings", to: home.settings)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let first = try Backup.make(home, reason: Backup.manual, now: now, copyDatabase: copyDatabase(home))
    let second = try Backup.make(home, reason: Backup.manual, now: now, copyDatabase: copyDatabase(home))
    #expect(first.name != second.name && Backup.list(home).count == 2)
}
