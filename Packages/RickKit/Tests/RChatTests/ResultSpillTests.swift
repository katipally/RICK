import Foundation
import Testing
@testable import RChat

struct ResultSpillTests {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-spill-\(UUID().uuidString)", isDirectory: true) }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    @Test func aResultOverTheBudgetIsSavedWholeAndRepliedAsItsStartAndOneFixedLine() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = ResultBudget(contextTokens: 2_048, spill: ResultSpill(folder: dir))
        let text = String(repeating: "line of output\n", count: 2_000)
        let shown = budget.spilling(text)
        let file = try #require(names(dir).first)
        #expect(names(dir).count == 1 && file.count == 28 && file.hasSuffix(".txt"))
        #expect(try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8) == text)
        #expect(shown.hasPrefix("line of output") && shown.hasSuffix("\nFull output saved at \(dir.appendingPathComponent(file).path); read it with files read using offset."))
        #expect(shown.count <= budget.characters && budget.cap(shown) == shown, "a replay of the stored result cuts nothing more")
        #expect(budget.spilling(text) == shown && names(dir).count == 1, "the same result gives the same bytes and the same file")
    }

    @Test func aResultThatFitsIsReturnedAsIsAndNothingIsWritten() {
        let dir = folder()
        let budget = ResultBudget(contextTokens: 2_048, spill: ResultSpill(folder: dir))
        #expect(budget.spilling("short") == "short" && names(dir).isEmpty)
    }

    @Test func withoutAFolderOrWhenItCannotBeWrittenTheResultIsCutAsBefore() throws {
        let text = String(repeating: "x", count: 10_000)
        #expect(ResultBudget(contextTokens: 2_048).spilling(text) == ResultBudget(contextTokens: 2_048).cap(text))
        let blocker = folder()
        try Data("file".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let blocked = ResultBudget(contextTokens: 2_048, spill: ResultSpill(folder: blocker.appendingPathComponent("results")))
        #expect(blocked.spilling(text) == blocked.cap(text) && blocked.spilling(text).contains("Ask for a narrower part"))
    }

    @Test func linesThatLookLikeACredentialAreSavedRedacted() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spill = ResultSpill(folder: dir)
        _ = try #require(spill.save("ok\napi_key = sk-live-abcdefghijklmnopqrstuvwxyz0123\nend"))
        let saved = try String(contentsOf: dir.appendingPathComponent(try #require(names(dir).first)), encoding: .utf8)
        #expect(saved == "ok\n[redacted]\nend")
    }

    @Test func savedResultsOlderThanADayAreRemovedOnTheNextSave() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spill = ResultSpill(folder: dir)
        _ = spill.save("first")
        _ = spill.save("second")
        #expect(names(dir).count == 2, "within a day nothing is removed")
        _ = spill.save("third", now: .now.addingTimeInterval(ResultSpill.maxAge + 60))
        let left = try names(dir).map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
        #expect(left == ["third"])
    }
}
