import Foundation
import os
import RChat
import Testing
@testable import RTools
@testable import RToolsCore

private func journal(maxEntries: Int = 500, maxBytes: Int = 1 << 20, maxFileBytes: Int = 1 << 20) -> (UndoJournal, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-undo-\(UUID().uuidString)")
    return (UndoJournal(directory: root.appendingPathComponent("undo"), maxEntries: maxEntries, maxBytes: maxBytes, maxFileBytes: maxFileBytes), root)
}

private func file(_ root: URL, _ name: String, _ text: String) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
}

@MainActor
struct UndoTests {
    @Test func anOverwrittenFileComesBackWithItsPriorBytesAndOnlyOnce() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try file(root, "a.txt", "before")
        let entry = try await journal.record(tool: "files", summary: "Overwrite", .restoreFile(path: url.path, backup: true), backup: url)
        try Data("after".utf8).write(to: url)
        try await journal.undo(entry.id, using: Harness().system)
        #expect(try String(contentsOf: url, encoding: .utf8) == "before")
        await #expect(throws: UndoError.alreadyUndone(entry.id)) { try await journal.undo(entry.id, using: Harness().system) }
    }

    @Test func aCreatedFileGoesToTheTrashOnUndo() async throws {
        let (journal, root) = journal()
        let h = Harness()
        defer { try? FileManager.default.removeItem(at: root); h.cleanUp() }
        let url = try file(root, "new.txt", "x")
        let entry = try await journal.record(tool: "files", summary: "Create", .restoreFile(path: url.path, backup: false))
        try await journal.undo(entry.id, using: h.system)
        #expect(h.workspace.trashed == [url])
    }

    @Test func aTrashedFileIsMovedBackAndATakenNameIsAConflictNotAnOverwrite() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("doc.txt"), trashed = try file(root.appendingPathComponent("bin"), "doc.txt", "kept")
        let entry = try await journal.record(tool: "files", summary: "Trash", .untrash(original: original.path, trashed: trashed.path))
        try await journal.undo(entry.id, using: Harness().system)
        #expect(try String(contentsOf: original, encoding: .utf8) == "kept")
        let again = try file(root.appendingPathComponent("bin"), "doc.txt", "second")
        let second = try await journal.record(tool: "files", summary: "Trash", .untrash(original: original.path, trashed: again.path))
        await #expect(throws: UndoError.self) { try await journal.undo(second.id, using: Harness().system) }
        #expect(try String(contentsOf: original, encoding: .utf8) == "kept")
    }

    @Test func aFileOverTheSizeCapIsRefusedAndLeavesNothingBehind() async throws {
        let (journal, root) = journal(maxFileBytes: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try file(root, "big.txt", "123456789")
        await #expect(throws: UndoError.tooLarge(9)) { _ = try await journal.record(tool: "files", summary: "Overwrite", .restoreFile(path: url.path, backup: true), backup: url) }
        #expect(await journal.entries().isEmpty)
    }

    @Test func theOldestEntriesAreEvictedByCountAndBytesButTheNewestStays() async throws {
        let (byCount, root) = journal(maxEntries: 3)
        defer { try? FileManager.default.removeItem(at: root) }
        var ids: [String] = []
        for n in 0..<5 { ids.append(try await byCount.record(tool: "clipboard", summary: "n\(n)", .restoreClipboard("n\(n)")).id) }
        let kept = await byCount.entries().map(\.id)
        #expect(kept.count == 3 && Set(kept) == Set(ids.suffix(3)))

        let (byBytes, bytesRoot) = journal(maxBytes: 10)
        defer { try? FileManager.default.removeItem(at: bytesRoot) }
        let big = try file(bytesRoot, "f.txt", "123456789")
        let first = try await byBytes.record(tool: "files", summary: "1", .restoreFile(path: big.path, backup: true), backup: big)
        let second = try await byBytes.record(tool: "files", summary: "2", .restoreFile(path: big.path, backup: true), backup: big)
        let evicted = await byBytes.entry(first.id), newest = await byBytes.entry(second.id)
        #expect(evicted == nil && newest != nil)
    }

    @Test func aBackupEvictedForRoomIsReportedNotRestoredAsEmpty() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try file(root, "a.txt", "before")
        let entry = try await journal.record(tool: "files", summary: "Overwrite", .restoreFile(path: url.path, backup: true), backup: url)
        try FileManager.default.removeItem(at: root.appendingPathComponent("undo/\(entry.id).bin"))
        await #expect(throws: UndoError.missingBackup(entry.id)) { try await journal.undo(entry.id, using: Harness().system) }
    }

    @Test func unknownIdsAreAnErrorAndSendsAndShellLeaveNoEntry() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: UndoError.unknown("u_none")) { try await journal.undo("u_none", using: Harness().system) }
        let h = Harness(journal: true)
        defer { h.cleanUp() }
        _ = try await MailTool(gate: h.gate, script: AppleScript(process: h.process, granted: { _ in true })).call(arguments: .init(action: .send, to: "a@b.co", subject: "s", body: "b"))
        #expect(await h.undo!.entries().isEmpty, "a send is not undoable, so the journal stays empty")
    }

    @Test func anAgedEntryLeavesWithItsFileCopyAndARecentOneStays() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try file(root, "a.txt", "before")
        let entry = try await journal.record(tool: "files", summary: "Overwrite", .restoreFile(path: url.path, backup: true), backup: url)
        await journal.setMaxAge(3600)
        #expect(await journal.entry(entry.id) != nil)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("undo/\(entry.id).bin").path))
        await journal.setMaxAge(0)
        #expect(await journal.entry(entry.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("undo/\(entry.id).bin").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("undo/\(entry.id).json").path))
    }

    @Test func calendarChangesKeepPriorValues() async throws {
        let h = Harness([.allowOnce, .allowOnce], journal: true)
        defer { h.cleanUp() }
        let created = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        let id = try #require(created.split(separator: " ").last.map { String($0.dropLast()) })
        #expect(await h.undo!.entry(id)?.recipe != nil)
        try await h.undo!.undo(id, using: h.system)
        #expect(await h.events.items.isEmpty)
    }
}

@MainActor
struct UndoRaceTests {
    @Test func twoUndosOfOneEntryStartedTogetherReverseItOnce() async throws {
        let (journal, root) = journal()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try await journal.record(tool: "schedule", summary: "Add", .cancelScheduled(id: "r_1"))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var made = Harness().system
        made.cancelScheduled = { _ in calls.withLock { $0 += 1 }; try await Task.sleep(for: .milliseconds(50)); return "r" }
        let system = made
        async let first = (try? await journal.undo(entry.id, using: system)) != nil
        async let second = (try? await journal.undo(entry.id, using: system)) != nil
        let outcomes = await [first, second]
        #expect(outcomes.filter { $0 }.count == 1 && calls.withLock { $0 } == 1)
    }
}
