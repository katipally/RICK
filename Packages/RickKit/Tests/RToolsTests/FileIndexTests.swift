import Foundation
import GRDB
import Synchronization
import Testing
@testable import RTools

struct IndexHarness {
    let base: URL
    let home: URL
    let index: FileIndex

    init(maxEntries: Int = 10_000, gate: IndexGate = .open, embedder: (any EntryEmbedder)? = nil) throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "rick-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appending(path: "home"), withIntermediateDirectories: true)
        base = URL(fileURLWithPath: FileIndex.canonical(made.path))
        home = base.appending(path: "home")
        let root = home.path
        index = try FileIndex(database: base.appending(path: "db/file-index.sqlite"), rules: FileIndexRules(home: root, secretFolders: FilePaths.secretFolders),
                              gate: gate, maxEntries: maxEntries, embedder: embedder, settle: .milliseconds(30), roots: { [root] })
    }

    func make(_ relative: String, _ text: String = "x") throws {
        let url = home.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func age(_ relative: String, days: Int) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-Double(days) * 86_400)], ofItemAtPath: home.appending(path: relative).path)
    }

    func crawl() async { await index.crawl(home.path) }
    func names(_ query: String, under scope: String? = nil) -> [String] { index.lexicalSearch(query, under: scope).map { String($0.path.dropFirst(home.path.count + 1)) } }
    func id(of relative: String) throws -> Int64? { try index.pool.read { try Int64.fetchOne($0, sql: "SELECT id FROM entry WHERE path = ?", arguments: [home.appending(path: relative).path]) } }
    func clean() { try? FileManager.default.removeItem(at: base) }
}

@Suite struct FileIndexTests {
    @Test func crawlIndexesFilesAndSkipsPrivateAndJunkFolders() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Documents/Finance/Q3 Budget.pdf")
        try h.make(".ssh/budget_key")
        try h.make("Library/Caches/budget.db")
        try h.make("proj/node_modules/pkg/budget.js")
        try h.make("Applications/Budget.app/Contents/Info.plist")
        try h.make("Documents/.hidden budget.txt")
        await h.crawl()
        #expect(h.names("budget") == ["Documents/Finance/Q3 Budget.pdf"])
        #expect(h.index.isReady)
    }

    @Test func renameKeepsIdentity() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/report.txt")
        await h.crawl()
        let before = try #require(try h.id(of: "a/report.txt"))
        try FileManager.default.moveItem(at: h.home.appending(path: "a/report.txt"), to: h.home.appending(path: "a/summary.txt"))
        await h.index.receive([.init(path: h.home.appending(path: "a/report.txt").path, rescan: false), .init(path: h.home.appending(path: "a/summary.txt").path, rescan: false)])
        await h.index.applyDirty()
        #expect(try h.id(of: "a/summary.txt") == before)
        #expect(h.names("report").isEmpty)
        #expect(h.names("summary") == ["a/summary.txt"])
    }

    @Test func movingAFolderRepathsItsDescendantsAndKeepsTheirIdentity() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("old/inner/notes.md")
        try h.make("elsewhere/keep.txt")
        await h.crawl()
        let before = try #require(try h.id(of: "old/inner/notes.md"))
        try FileManager.default.moveItem(at: h.home.appending(path: "old"), to: h.home.appending(path: "elsewhere/new"))
        await h.index.receive(["old", "elsewhere/new"].map { .init(path: h.home.appending(path: $0).path, rescan: false) })
        await h.index.applyDirty()
        #expect(try h.id(of: "elsewhere/new/inner/notes.md") == before)
        #expect(h.names("notes") == ["elsewhere/new/inner/notes.md"])
        #expect(h.names("new inner").first == "elsewhere/new/inner")
    }

    @Test func aMoveSeenOnlyByAFullPassKeepsIdentityToo() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("x/one.txt")
        try h.make("y/two.txt")
        await h.crawl()
        let before = try #require(try h.id(of: "x/one.txt"))
        try FileManager.default.moveItem(at: h.home.appending(path: "x/one.txt"), to: h.home.appending(path: "y/one.txt"))
        await h.crawl()
        #expect(try h.id(of: "y/one.txt") == before)
        #expect(try h.id(of: "x/one.txt") == nil)
    }

    @Test func deletedFilesAndFoldersLeaveTheIndex() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("gone/a/plan.txt")
        try h.make("stay/plan2.txt")
        await h.crawl()
        try FileManager.default.removeItem(at: h.home.appending(path: "gone"))
        await h.index.receive([.init(path: h.home.appending(path: "gone").path, rescan: false)])
        await h.index.applyDirty()
        #expect(h.names("plan") == ["stay/plan2.txt"])
        #expect(h.index.status.entries == 3)
    }

    @Test func newFilesInNewFoldersAreFoundFromTheFolderEventAlone() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("seed.txt")
        await h.crawl()
        try h.make("fresh/deep/invoice.pdf")
        await h.index.receive([.init(path: h.home.appending(path: "fresh").path, rescan: false)])
        await h.index.applyDirty()
        #expect(h.names("invoice") == ["fresh/deep/invoice.pdf"])
    }

    @Test func droppedEventsAreRepairedByARescan() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/one.txt")
        try h.make("b/two.txt")
        await h.crawl()
        try FileManager.default.removeItem(at: h.home.appending(path: "a/one.txt"))
        try h.make("b/three.txt")
        await h.index.receive([.init(path: h.home.appending(path: "b").path, rescan: true)])
        await h.index.drain()
        #expect(h.names("three") == ["b/three.txt"])
        #expect(h.names("one") == ["a/one.txt"], "outside the rescanned folder nothing is touched")
        await h.index.receive([.init(path: "/", rescan: true)])
        await h.index.drain()
        #expect(h.names("one").isEmpty)
    }

    @Test func eventsUnderHiddenAndLibraryFoldersAreIgnored() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("seed.txt")
        await h.crawl()
        try h.make(".git/objects/budget")
        try h.make("Library/Logs/budget.log")
        await h.index.receive([".git/objects/budget", "Library/Logs/budget.log"].map { .init(path: h.home.appending(path: $0).path, rescan: false) })
        await h.index.applyDirty()
        #expect(h.names("budget").isEmpty)
    }

    @Test func nameMatchesOutrankFolderMatchesAndPrefixesOutrankMidWord() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Budget/readme.txt")
        try h.make("Docs/budget.xlsx")
        try h.make("Docs/mybudgetish.txt")
        await h.crawl()
        #expect(h.names("budget") == ["Budget", "Docs/budget.xlsx", "Budget/readme.txt", "Docs/mybudgetish.txt"])
    }

    @Test func anExactNameBeatsLongerNamesThatStartTheSame() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Docs/invoice march final.pdf")
        try h.make("Docs/invoice.pdf")
        try h.make("Docs/invoice backup.pdf")
        await h.crawl()
        #expect(h.names("invoice").first == "Docs/invoice.pdf")
    }

    @Test func equalNamesFallBackToShallowerThenNewer() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("deep/er/still/plan.txt")
        try h.make("plan.txt")
        try h.make("old/plan.txt")
        try h.make("new/plan.txt")
        try h.age("old/plan.txt", days: 2_000)
        await h.crawl()
        let found = h.names("plan")
        #expect(found.first == "plan.txt")
        #expect(try #require(found.firstIndex(of: "new/plan.txt")) < #require(found.firstIndex(of: "old/plan.txt")))
    }

    @Test func theSubstringFallbackKeepsTheBestRowsNotTheFirst() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        for i in 0..<(FileIndex.substringCap * 2 + 1) {
            try h.make("old/xfoobarx \(i).txt", "")
            try h.age("old/xfoobarx \(i).txt", days: 3_000)
        }
        try h.make("fresh/zfoobarz.txt")
        await h.crawl()
        #expect(h.names("ooba").first == "fresh/zfoobarz.txt")
        #expect(h.index.lexicalSearch("ooba", limit: 500).count == FileIndex.substringCap)
    }

    @Test func aShortWordNeverTriggersTheSubstringScan() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Apps/Safari.txt")
        await h.crawl()
        #expect(h.names("fa").isEmpty, "two letters only match at the start of a word")
        #expect(h.names("fari") == ["Apps/Safari.txt"])
    }

    @Test func aPlentifulWordIndexResultSkipsTheSubstringScan() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        for i in 0..<FileIndex.substringBelow { try h.make("many/report \(i).txt") }
        try h.make("many/xreportx.txt")
        await h.crawl()
        let found = h.names("report")
        #expect(found.count == FileIndex.substringBelow && !found.contains("many/xreportx.txt"))
    }

    @Test func allWordsMustMatchBeforeAnyWordDoes() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/alpha beta notes.txt")
        try h.make("b/alpha gamma.txt")
        try h.make("c/beta delta.txt")
        await h.crawl()
        #expect(h.index.lexicalSearch("alpha beta", limit: 1).map(\.name) == ["alpha beta notes.txt"])
        let wide = h.index.lexicalSearch("alpha beta", limit: 10).map(\.name)
        #expect(wide.first == "alpha beta notes.txt" && Set(wide) == ["alpha beta notes.txt", "alpha gamma.txt", "beta delta.txt"])
    }

    @Test func midWordQueriesStillFindTheFile() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Apps/Safari.txt")
        await h.crawl()
        #expect(h.names("fari") == ["Apps/Safari.txt"])
    }

    @Test func nothingFoundIsReportedAsNothing() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("Docs/budget.xlsx")
        try h.make("Docs/notes.txt")
        await h.crawl()
        #expect(h.names("zzqx").isEmpty)
        #expect(h.names("   ").isEmpty)
        #expect(h.names("budget quarterly forecast").isEmpty, "one word of three is below the bar")
        #expect(h.names("budget xlsx") == ["Docs/budget.xlsx"])
    }

    @Test func accentsCasePluralsAndScopeAreHonoured() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/Café Menu.pdf")
        try h.make("b/Café Menu.docx")
        await h.crawl()
        #expect(h.names("CAFE").count == 2)
        #expect(h.names("menus").count == 2)
        #expect(h.names("cafe", under: h.home.appending(path: "a").path) == ["a/Café Menu.pdf"])
    }

    @Test func aHugeResultSetIsBoundedAndALongNameIsKept() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        for i in 0..<600 { try h.make("many/report \(i).txt", "") }
        let long = String(repeating: "verylongname", count: 15) + ".txt"
        try h.make("many/\(long)")
        await h.crawl()
        #expect(h.index.lexicalSearch("report", limit: 50).count == 50)
        #expect(h.names("verylongname").first == "many/" + long)
    }

    @Test func theEntryCapStopsGrowthAndSaysSo() async throws {
        let h = try IndexHarness(maxEntries: 5); defer { h.clean() }
        for i in 0..<20 { try h.make("f\(i).txt") }
        await h.crawl()
        #expect(h.index.status.entries <= 5)
        #expect(h.index.status.isCapped)
    }

    @Test func aCorruptFileIsReplacedAtOpen() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("alpha.txt")
        await h.crawl()
        await h.index.stop()
        try? h.index.pool.close()
        let url = h.base.appending(path: "db/file-index.sqlite")
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        try Data(repeating: 0x41, count: 8192).write(to: url)
        let root = h.home.path
        let reopened = try FileIndex(database: url, rules: FileIndexRules(home: root, secretFolders: []), gate: .open, roots: { [root] })
        #expect(!reopened.isReady)
        #expect(reopened.status.entries == 0)
        await reopened.crawl(root)
        #expect(reopened.lexicalSearch("alpha").map(\.name) == ["alpha.txt"])
    }

    @Test func rebuildDropsTheFileAndCrawlsAgain() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("keep.txt")
        await h.crawl()
        await h.index.rebuild()
        for _ in 0..<200 where !h.index.isReady { try await Task.sleep(for: .milliseconds(50)) }
        #expect(h.index.isReady)
        #expect(h.names("keep") == ["keep.txt"])
        await h.index.stop()
    }

    @Test func aPressuredMacHoldsTheCrawlUntilItClears() async throws {
        let open = Mutex(false)
        let gate = IndexGate(isClear: { open.withLock { $0 } }, waitForChange: { try? await Task.sleep(for: .milliseconds(10)) })
        let h = try IndexHarness(gate: gate); defer { h.clean() }
        try h.make("a/file.txt")
        let crawl = Task { await h.crawl() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.names("file").isEmpty)
        #expect(!h.index.isReady)
        open.withLock { $0 = true }
        await crawl.value
        #expect(h.names("file") == ["a/file.txt"])
    }

    @Test func aFolderThatCannotBeReadKeepsItsRowsAndIsCounted() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("locked/secret plan.txt")
        await h.crawl()
        let locked = h.home.appending(path: "locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        await h.crawl()
        #expect(h.index.status.deniedFolders >= 1)
        #expect(h.names("plan") == ["locked/secret plan.txt"])
    }

    @Test func liveFileEventsReachTheIndex() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("seed.txt")
        await h.index.start()
        for _ in 0..<200 where !h.index.isReady { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(500))
        try h.make("live/arrival.txt")
        for _ in 0..<200 where h.names("arrival").isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(h.names("arrival") == ["live/arrival.txt"])
        await h.index.stop()
    }

    @Test func eventIDsAreSavedOnlyOnceTheEventsAreAppliedAndOnlyForTheSameRootsAndVolume() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("seed.txt")
        await h.crawl()
        #expect(await h.index.savedResume() == nil)
        try h.make("new.txt")
        await h.index.receive([.init(path: h.home.appending(path: "new.txt").path, rescan: false, id: 4_242)])
        await h.index.drain()
        #expect(await h.index.savedResume() == 4_242)
        #expect(h.names("new") == ["new.txt"])
    }

    @Test func aResumeIsUsableOnlyForTheSameRootsAndVolumeAndNotWhenOld() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let saved = EventResume(id: 9, key: "a|v", at: now.timeIntervalSince1970 - 3_600)
        #expect(saved.isUsable(key: "a|v", now: now))
        #expect(!saved.isUsable(key: "b|v", now: now), "other roots")
        #expect(!saved.isUsable(key: "a|w", now: now), "another volume")
        #expect(!saved.isUsable(key: nil, now: now), "roots across volumes")
        #expect(!saved.isUsable(key: "a|v", now: now + EventResume.maxAge), "too old")
        #expect(!EventResume(id: 9, key: "a|v", at: now.timeIntervalSince1970 + 60).isUsable(key: "a|v", now: now), "a clock set back")
        #expect(EventResume.key(roots: []) == nil)
        #expect(EventResume.key(roots: ["/"]) != nil)
    }

    @Test func eventsThatDistrustTheHistoryRescanEveryRoot() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/one.txt")
        await h.crawl()
        try h.make("a/two.txt")
        await h.index.receive([.init(path: "/", rescan: true, everything: true, id: 1)])
        await h.index.drain()
        #expect(h.names("two") == ["a/two.txt"])
    }
}
