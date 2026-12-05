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

private struct Full: Error {}

@Test func anOlderFolderIsBackedUpOnceAndNothingIsDeleted() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    let files = [home.settings, home.database, URL(fileURLWithPath: home.database.path + "-wal"), home.history.appendingPathComponent("h.md"), home.attachments.appendingPathComponent("a.png"),
                 home.jobs.appendingPathComponent("j.md"), home.memory.appendingPathComponent("m.md")]
    for file in files { try put(file) }
    var reasons: [String] = []
    let first = try StorageFormat.upgrade(home, version: StorageFormat.current) { reasons.append($0) }
    #expect(first == "format-0" && reasons == ["format-0"] && files.allSatisfy { fm.fileExists(atPath: $0.path) })
    let again = try StorageFormat.upgrade(home) { reasons.append($0) }
    #expect(again == nil && reasons.count == 1, "a folder already at this version is left alone")
    let newer = try StorageFormat.upgrade(home, version: StorageFormat.current + 1) { reasons.append($0) }
    #expect(newer == "format-\(StorageFormat.current)" && files.allSatisfy { fm.fileExists(atPath: $0.path) })
}

@Test func aFolderWithNothingOfRicksIsOnlyMarked() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    var called = false
    let now = try StorageFormat.upgrade(home) { _ in called = true }
    let newer = try StorageFormat.upgrade(home, version: StorageFormat.current + 1) { _ in called = true }
    #expect(now == nil && newer == nil && !called)
}

@Test func aFailedBackupLeavesTheFolderUnmarkedAndUntouchedSoTheNextLaunchTriesAgain() throws {
    let (home, folder) = try home()
    defer { try? fm.removeItem(at: folder) }
    try put(home.settings)
    #expect(throws: Full.self) { try StorageFormat.upgrade(home) { _ in throw Full() } }
    #expect(fm.fileExists(atPath: home.settings.path))
    var reasons: [String] = []
    try StorageFormat.upgrade(home) { reasons.append($0) }
    #expect(reasons == ["format-0"])
}
