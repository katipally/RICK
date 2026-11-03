import Foundation
import Testing
@testable import RTools

struct SpotlightSearchTests {
    static let home = "/Users/me"

    static func search(name: [SpotlightSearch.Item] = [], content: [SpotlightSearch.Item] = [], log: QueryLog = QueryLog()) -> SpotlightSearch {
        SpotlightSearch(home: home, source: { predicate, scopes, cap, _ in
            log.record(predicate, scopes, cap)
            return predicate.hasPrefix("kMDItemFSName") ? name : content
        })
    }

    static func file(_ path: String, directory: Bool = false, age: Double = 0) -> SpotlightSearch.Item {
        .init(path: path, name: (path as NSString).lastPathComponent, isDirectory: directory, modified: Date(timeIntervalSinceNow: -86_400 * age))
    }

    @Test func queryTextIsEscapedAndWildcardsSplitWords() {
        #expect(SpotlightSearch.terms(#"say "hi" a*b \"#) == ["say", #""hi""#, "a", "b", "\\"])
        #expect(SpotlightSearch.terms("  * ").isEmpty)
        #expect(SpotlightSearch.terms((1...20).map(String.init).joined(separator: " ")).count == SpotlightSearch.maxWords)
        #expect(SpotlightSearch.namePredicate([#"a"b"#, #"c\d"#]) == #"kMDItemFSName == "*a\"b*"cd && kMDItemFSName == "*c\\d*"cd"#)
        #expect(SpotlightSearch.contentPredicate(["turbine", #"x"y"#]) == #"kMDItemTextContent == "turbine*"cdw && kMDItemTextContent == "x\"y*"cdw"#)
    }

    @Test func wordsWithoutLettersOrDigitsStayOutOfTheTextQuery() async {
        let log = QueryLog()
        let search = Self.search(log: log)
        _ = await search.search("(((", mode: .thorough)
        #expect(log.queries.map(\.predicate) == [#"kMDItemFSName == "*(((*"cd"#], "a bare prefix of punctuation would match every text file")
        let mixed = QueryLog()
        _ = await Self.search(log: mixed).search("turbine (((", mode: .thorough)
        #expect(mixed.queries.contains { $0.predicate == #"kMDItemTextContent == "turbine*"cdw"# })
    }

    @Test func aScopeInsideABuildFolderIsJudgedOnlyBelowItself() {
        let search = Self.search()
        let scope = "/Users/me/build/app"
        #expect(!search.isVisible(Self.file(scope + "/notes.txt")))
        #expect(search.isVisible(Self.file(scope + "/notes.txt"), under: scope))
        #expect(search.isVisible(Self.file(scope + "/notes.txt"), under: scope + "/"))
        #expect(!search.isVisible(Self.file(scope + "/node_modules/notes.txt"), under: scope))
        #expect(!search.isVisible(Self.file(scope + "/.git/notes.txt"), under: scope))
    }

    @Test func theHomeFolderIsSearchedAsItsVisibleFoldersAndFilesInItAreMatchedByName() async throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "spotlight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        for folder in ["Documents", "Desktop", "Library", ".config", "node_modules", "Tool.app", "Docs.xcodeproj"] { try fm.createDirectory(at: tmp.appending(path: folder), withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: tmp.appending(path: "budget-2026.txt"))
        let log = QueryLog()
        let search = SpotlightSearch(home: tmp.path, source: { predicate, scopes, cap, _ in log.record(predicate, scopes, cap); return [] })
        let hits = await search.search("budget", mode: .thorough)
        #expect(hits.map(\.name) == ["budget-2026.txt"] && hits.first?.via == .name, "no query can reach a file that sits directly in the home folder")
        let home = tmp.path
        #expect(log.queries.first { $0.cap == SpotlightSearch.candidateCap }?.scopes.sorted() == [home + "/Desktop", home + "/Documents"], "no hidden, Library, junk, app or package folders")
        try fm.createDirectory(at: tmp.appending(path: "Projects"), withIntermediateDirectories: true)
        let again = QueryLog()
        _ = await SpotlightSearch(home: home, source: { predicate, scopes, cap, _ in again.record(predicate, scopes, cap); return [] }).search("budget", mode: .thorough)
        #expect(again.queries.first { $0.cap == SpotlightSearch.candidateCap }?.scopes.contains(home + "/Projects") == true, "a new folder is seen once the home folder changes")
    }

    @Test func junkHiddenLibrarySecretAndPackageInsidesAreDropped() {
        let search = Self.search()
        func visible(_ path: String, directory: Bool = false) -> Bool { search.isVisible(Self.file(path, directory: directory)) }
        #expect(visible("/Users/me/Documents/readme.md"))
        #expect(visible("/Users/me/Documents/Project.xcodeproj", directory: true))
        #expect(!visible("/Users/me/app/node_modules/pkg/readme.md"))
        #expect(!visible("/Users/me/app/DerivedData/x/readme.md"))
        #expect(!visible("/Users/me/app/build/readme.md"))
        #expect(!visible("/Users/me/.cache/readme.md"))
        #expect(!visible("/Users/me/Documents/.hidden.md"))
        #expect(!visible("/Users/me/Library/Caches/readme.md"))
        #expect(!visible("/Users/me/Applications/Foo.app", directory: true))
        #expect(!visible("/Users/me/Applications/Foo.app/Contents/readme.md"))
        #expect(!visible("/Users/me/Pictures/Photos.photoslibrary/database/x.jpg"))
        #expect(!visible("/Users/me/.ssh", directory: true))
        #expect(!visible("/Users/me/Library/Application Support/Firefox/profile.db"))
    }

    @Test func iCloudDriveAndExternalVolumesStayVisibleThoughTheyLiveWhereLibraryDoesNot() {
        let search = Self.search()
        let cloud = "/Users/me/Library/Mobile Documents/com~apple~CloudDocs"
        #expect(search.isVisible(Self.file(cloud + "/Taxes/2024.pdf")))
        #expect(!search.isVisible(Self.file(cloud + "/proj/node_modules/x.js")))
        #expect(!search.isVisible(Self.file("/Users/me/Library/Mobile Documents/com~apple~Notes/x.txt")))
        #expect(search.isVisible(Self.file("/Volumes/Backup/Photos/a.jpg")))
        #expect(!search.isVisible(Self.file("/Volumes/Backup/.Spotlight-V100/a")))
        #expect(!search.isVisible(Self.file("/Volumes/Backup/proj/node_modules/a.js")))
    }

    @Test func nameHitsRankByNameThenRecencyThenDepthAndContentHitsFollow() async throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "spotlight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let home = tmp.path
        func make(_ path: String) throws -> String {
            let url = tmp.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            return url.path
        }
        let exact = try make("Docs/report.txt"), prefix = try make("Docs/report-final-draft-v2.txt"), deep = try make("a/b/c/d/report.txt"), text = try make("Docs/notes.txt")
        let search = SpotlightSearch(home: home, source: { predicate, _, _, _ in
            predicate.hasPrefix("kMDItemFSName") ? [.init(path: prefix, name: "report-final-draft-v2.txt"), .init(path: deep, name: "report.txt"), .init(path: exact, name: "report.txt")] : [.init(path: text, name: "notes.txt")]
        })
        let hits = await search.search("report", mode: .thorough)
        #expect(hits.map(\.path) == [exact, deep, prefix, text])
        #expect(hits.map(\.via) == [.name, .name, .name, .content])
        #expect(await search.search("report", limit: 2, mode: .thorough).map(\.path) == [exact, deep])
    }

    @Test func aFileThatNoLongerExistsIsLeftOut() async {
        let search = Self.search(name: [Self.file("/Users/me/gone.txt")])
        #expect(await search.search("gone", mode: .thorough).isEmpty)
    }

    @Test func contentIsSearchedOnlyWhenAskedAndWhenInteractiveOnlyForRealWords() async {
        let log = QueryLog()
        let search = Self.search(log: log)
        _ = await search.search("ab", inside: true)
        #expect(log.queries.allSatisfy { $0.predicate.hasPrefix("kMDItemFSName") }, "two letters would match half the disk by text")
        _ = await search.search("ab", mode: .thorough)
        #expect(log.queries.contains { $0.predicate.hasPrefix("kMDItemTextContent") })
        let off = QueryLog()
        _ = await Self.search(log: off).search("budget", mode: .thorough, inside: false)
        #expect(off.queries.allSatisfy { $0.predicate.hasPrefix("kMDItemFSName") })
    }

    @Test func queriesAreCappedAndScoped() async {
        let log = QueryLog()
        _ = await Self.search(log: log).search("budget", mode: .thorough)
        #expect(log.queries.contains { $0.scopes == [Self.home] && $0.cap == SpotlightSearch.candidateCap })
        #expect(log.queries.allSatisfy { $0.cap <= SpotlightSearch.candidateCap })
        let scoped = QueryLog()
        _ = await Self.search(log: scoped).search("budget", under: "/Users/me/Documents", mode: .thorough)
        #expect(scoped.queries.allSatisfy { $0.scopes == ["/Users/me/Documents"] })
    }

    @Test func interactiveContentHitsGetASnippetAndNameHitsDoNot() async throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "spotlight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let notes = tmp.appending(path: "notes.txt"), secret = tmp.appending(path: ".env"), named = tmp.appending(path: "turbine.txt"), pdf = tmp.appending(path: "q3.pdf")
        try Data(("intro line\n" + String(repeating: "filler ", count: 40) + "the Turbine blades wore early\nmore").utf8).write(to: notes)
        try Data("TURBINE_KEY=abc".utf8).write(to: secret)
        for url in [named, pdf] { try Data("turbine".utf8).write(to: url) }
        let search = SpotlightSearch(home: tmp.path, source: { predicate, _, _, _ in
            predicate.hasPrefix("kMDItemFSName") ? [.init(path: named.path, name: "turbine.txt")] : [notes, secret, pdf].map { .init(path: $0.path, name: $0.lastPathComponent) }
        })
        let hits = await search.search("turbine")
        let byName = Dictionary(uniqueKeysWithValues: hits.map { ($0.name, $0) })
        #expect(byName["turbine.txt"]?.snippet == nil && byName["turbine.txt"]?.via == .name)
        let snippet = try #require(byName["notes.txt"]?.snippet)
        #expect(snippet.contains("Turbine blades wore early") && !snippet.contains("\n") && byName["notes.txt"]?.via == .content)
        #expect(byName["q3.pdf"]?.snippet == nil && byName["q3.pdf"]?.via == .content, "a PDF is listed without reading it")
    }

    @Test func spotlightAnsweringNothingOrFailingGivesNoHitsAndNoCrash() async {
        let live = await SpotlightSearch.live(#"kMDItemFSName == "*zzqx*"cd"#, ["/nonexistent-folder-for-rick"], 10, .seconds(1))
        #expect(live.isEmpty)
        #expect(await Self.search().search("   ").isEmpty)
        #expect(await Self.search().search("x", limit: 0).isEmpty)
    }

    @Test func aSupersededSearchStopsItsQuery() async {
        let started = Date()
        let task = Task { await SpotlightSearch.live(#"kMDItemFSName == "*a*"cd"#, ["/"], 1_000_000, .seconds(20)) }
        task.cancel()
        _ = await task.value
        #expect(Date().timeIntervalSince(started) < 5)
    }
}
