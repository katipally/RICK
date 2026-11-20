import Foundation
import Testing
@testable import RHome

private var fm: FileManager { .default }

private func home() throws -> (RickHome, URL) {
    let folder = fm.temporaryDirectory.appendingPathComponent("rick-format-\(UUID().uuidString)", isDirectory: true)
    let home = RickHome(root: folder.appendingPathComponent(".rick", isDirectory: true))
    try home.prepare()
    return (home, folder)
}

private func put(_ url: URL) throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: url)
}

@Test func anOlderFolderLosesItsSettingsChatsAndTasksOnceAndKeepsEverythingElse() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    let legacy = folder.appendingPathComponent("legacy", isDirectory: true)
    let doomed = [home.settings, home.database, URL(fileURLWithPath: home.database.path + "-wal"), home.history.appendingPathComponent("h.md"), home.attachments.appendingPathComponent("a.png"), home.jobs.appendingPathComponent("j.md")]
    let kept = [home.memory.appendingPathComponent("m.md"), home.skills.appendingPathComponent("s/SKILL.md")]
    for file in doomed + kept { try put(file) }
    let removed = try StorageFormat.upgrade(home, legacy: legacy)
    #expect(!removed.isEmpty && doomed.allSatisfy { !fm.fileExists(atPath: $0.path) } && kept.allSatisfy { fm.fileExists(atPath: $0.path) })
    try put(home.settings)
    #expect(try StorageFormat.upgrade(home, legacy: legacy).isEmpty && fm.fileExists(atPath: home.settings.path), "a folder already at this version is left alone")
}

@Test func aFolderWithNothingOfRicksIsOnlyMarkedAndANewerVersionClearsAgain() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    let legacy = folder.appendingPathComponent("legacy", isDirectory: true)
    for url in [home.history, home.attachments, home.jobs] where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
    #expect(try StorageFormat.upgrade(home, legacy: legacy).isEmpty)
    try put(home.settings)
    #expect(try StorageFormat.upgrade(home, legacy: legacy, version: StorageFormat.current + 1).contains(home.settings.path) && !fm.fileExists(atPath: home.settings.path))
}
