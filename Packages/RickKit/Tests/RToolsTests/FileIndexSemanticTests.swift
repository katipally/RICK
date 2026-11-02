import Foundation
import GRDB
import Synchronization
import Testing
@testable import RTools

/// Words become one hot buckets, with a few synonyms folded together, so meaning is exact and a test can say what should match.
actor FakeEmbedder: EntryEmbedder {
    nonisolated let signature: String
    nonisolated let dimensions = 1024
    static let synonyms = ["bill": "invoice", "receipt": "invoice", "picture": "photo"]
    /// The words a name is about; the rest is noise around them.
    static let concepts: Set = ["invoice", "photo"]
    private(set) var texts: [String] = []
    private(set) var installs = 0
    var failure: EmbedderError?
    var installable = true

    init(signature: String = "fake v1", failure: EmbedderError? = nil) { self.signature = signature; self.failure = failure }

    func embed(_ batch: [String], as role: EmbeddingRole) async throws -> [[Float]] {
        if let failure { throw failure }
        if role == .document { texts += batch }
        return batch.map { text in
            var v = [Float](repeating: 0, count: 1024)
            for word in FileIndex.words(text) { let concept = Self.synonyms[word] ?? word; v[Self.bucket(concept)] += Self.concepts.contains(concept) ? 10 : 1 }
            let norm = max(v.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1)
            return v.map { $0 / norm }
        }
    }

    static func bucket(_ word: String) -> Int { Int(word.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 } % 1024) }

    func install() async throws {
        installs += 1
        guard installable else { throw URLError(.notConnectedToInternet) }
        failure = nil
    }

    func unload() async {}
    func setFailure(_ new: EmbedderError?) { failure = new }
    func embedded() -> [String] { texts }
}

private func eventually(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Enough unrelated rows for a lone concept match to stand several deviations above the rest.
private func fill(_ h: IndexHarness, _ count: Int = 80) throws {
    for i in 0..<count { try h.make("misc/quarry\(i) lagoon\(i * 7).dat") }
}

@Suite struct FileIndexSemanticTests {
    @Test func meaningFindsWhatNoWordMatches() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h)
        try h.make("Finance/invoice march.pdf")
        try h.make("Gallery/holiday photo.jpg")
        await h.crawl()
        let total = h.index.status.entries
        #expect(await eventually { h.index.status.vectors == total })
        #expect(h.names("bill").isEmpty)
        #expect(await h.index.search("bill").map(\.name) == ["invoice march.pdf"])
        let picture = await h.index.search("picture").map(\.name)
        #expect(picture.contains("holiday photo.jpg"))
    }

    @Test func aQueryThatMatchesNothingStaysEmpty() async throws {
        let h = try IndexHarness(embedder: FakeEmbedder()); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h)
        try h.make("a/invoice march.pdf")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        #expect(await h.index.search("zebra crossing").isEmpty)
    }

    @Test func aWordMatchStaysAboveAMeaningOnlyMatch() async throws {
        let h = try IndexHarness(embedder: FakeEmbedder()); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h)
        try h.make("a/bill of sale.txt")
        try h.make("a/invoice march.pdf")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        #expect(await h.index.search("bill").map(\.name) == ["bill of sale.txt", "invoice march.pdf"])
    }

    @Test func aMoveKeepsItsVectorAndARenameMakesANewOne() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h, 40)
        try h.make("a/invoice march.pdf")
        try h.make("b/keep.txt")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        let id = try #require(try h.id(of: "a/invoice march.pdf"))
        let before = await fake.embedded().count
        try FileManager.default.moveItem(at: h.home.appending(path: "a/invoice march.pdf"), to: h.home.appending(path: "b/invoice march.pdf"))
        await h.index.receive([.init(path: h.home.appending(path: "a/invoice march.pdf").path, rescan: false), .init(path: h.home.appending(path: "b/invoice march.pdf").path, rescan: false)])
        await h.index.applyDirty()
        #expect(try h.id(of: "b/invoice march.pdf") == id)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await fake.embedded().count == before)
        #expect(await h.index.search("bill").map(\.name) == ["invoice march.pdf"])

        try FileManager.default.moveItem(at: h.home.appending(path: "b/invoice march.pdf"), to: h.home.appending(path: "b/lagoon sunrise.pdf"))
        await h.index.receive([.init(path: h.home.appending(path: "b/invoice march.pdf").path, rescan: false), .init(path: h.home.appending(path: "b/lagoon sunrise.pdf").path, rescan: false)])
        await h.index.applyDirty()
        #expect(await eventually { await fake.embedded().contains("lagoon sunrise.pdf") })
        #expect(await eventually { await h.index.search("bill").isEmpty })
    }

    @Test func aPassEmbedsOnlyWhatChangedAndRemembersHowFarItGot() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h, 30)
        try h.make("a/invoice march.pdf")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        func tracking() throws -> (through: Int64?, queued: Int) {
            try h.index.pool.read { db in
                (try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'embedded_through'").flatMap(Int64.init), try Int.fetchOne(db, sql: "SELECT count(*) FROM embed_todo") ?? -1)
            }
        }
        let top = try await h.index.pool.read { try Int64.fetchOne($0, sql: "SELECT max(id) FROM entry") }
        var state = try tracking()
        #expect(state.through == top && state.queued == 0)

        let before = await fake.embedded().count
        h.index.semantic?.nudge()
        try await Task.sleep(for: .milliseconds(300))
        #expect(await fake.embedded().count == before)

        try h.make("a/photo of a lagoon.jpg")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        #expect(await fake.embedded().count == before + 1)
        state = try tracking()
        #expect(state.queued == 0)
    }

    @Test func aDeletedFileLosesItsVectorAndAReusedIdIsEmbeddedAgain() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h, 20)
        try h.make("z/last file.txt")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        let lastID = try #require(try h.id(of: "z/last file.txt"))

        try FileManager.default.removeItem(at: h.home.appending(path: "z/last file.txt"))
        await h.index.receive([.init(path: h.home.appending(path: "z/last file.txt").path, rescan: false)])
        await h.index.applyDirty()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })

        try h.make("z/fresh invoice.txt")
        await h.index.receive([.init(path: h.home.appending(path: "z/fresh invoice.txt").path, rescan: false)])
        await h.index.applyDirty()
        #expect(try h.id(of: "z/fresh invoice.txt") == lastID)
        #expect(await eventually { await fake.embedded().contains("fresh invoice.txt") })
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
    }

    @Test func embeddingWaitsOutAChatTurn() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        let answering = Mutex(true)
        await h.index.semantic?.start()
        await h.index.semantic?.pauseDuringTurns(isActive: { answering.withLock { $0 } }, waitForEnd: {
            while answering.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
        })
        try fill(h, 10)
        await h.crawl()
        try await Task.sleep(for: .milliseconds(400))
        #expect(h.index.status.vectors == 0)
        #expect(await fake.embedded().isEmpty)
        answering.withLock { $0 = false }
        #expect(await eventually { h.index.status.vectors == h.index.status.entries && h.index.status.entries > 0 })
    }

    @Test func secretAndJunkFoldersAreNeverEmbedded() async throws {
        let fake = FakeEmbedder()
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h, 10)
        try h.make(".ssh/id_secretkey")
        try h.make("proj/node_modules/pkg/junkfile.js")
        try h.make("Library/Caches/librarything.db")
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries })
        let seen = await fake.embedded().joined(separator: " ")
        #expect(!seen.contains("secretkey") && !seen.contains("junkfile") && !seen.contains("librarything"))
    }

    @Test func aMissingModelLeavesKeywordSearchWholeAndOfflineInstallFailsQuietly() async throws {
        let fake = FakeEmbedder(failure: .notInstalled)
        await fake.setInstallable(false)
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try h.make("a/budget plan.txt")
        await h.crawl()
        #expect(await eventually { await fake.installs >= 1 })
        #expect(h.index.status.vectors == 0)
        #expect(await h.index.search("budget").map(\.name) == ["budget plan.txt"])
    }

    @Test func aModelThatInstallsMidwayStartsFillingWithoutARestart() async throws {
        let fake = FakeEmbedder(failure: .notInstalled)
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try fill(h, 20)
        await h.crawl()
        #expect(await eventually { h.index.status.vectors == h.index.status.entries && h.index.status.entries > 0 })
        #expect(await fake.installs == 1)
    }

    @Test func shortMemoryKeepsKeywordSearchAndWritesNothing() async throws {
        let fake = FakeEmbedder(failure: .unavailable("memory"))
        let h = try IndexHarness(embedder: fake); defer { h.clean() }
        await h.index.semantic?.start()
        try h.make("a/budget plan.txt")
        await h.crawl()
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.index.status.vectors == 0)
        #expect(await h.index.search("budget").map(\.name) == ["budget plan.txt"])
    }

    @Test func aCorruptVectorFileIsReplacedAndTheTextIndexSurvives() async throws {
        let h = try IndexHarness(); defer { h.clean() }
        try h.make("a/budget plan.txt")
        await h.crawl()
        let url = FileIndex.vectorsURL(h.base.appending(path: "db/file-index.sqlite"))
        try Data("not a database at all, just bytes".utf8).write(to: url)
        let fake = FakeEmbedder()
        let root = h.home.path
        let reopened = try FileIndex(database: h.base.appending(path: "db/file-index.sqlite"), rules: FileIndexRules(home: root, secretFolders: []), gate: .open, embedder: fake, settle: .milliseconds(30), roots: { [root] })
        #expect(reopened.isReady)
        #expect(reopened.lexicalSearch("budget").map(\.name) == ["budget plan.txt"])
        await reopened.start()
        #expect(await eventually { reopened.status.vectors == reopened.status.entries && reopened.status.entries > 0 })
        await reopened.stop()
    }

    @Test func anotherModelSignatureDropsTheOldVectors() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "rick-vec-\(UUID().uuidString).sqlite")
        defer { VectorStore.removeFiles(url) }
        let first = try #require(VectorStore.open(url, signature: "a", dimensions: 4))
        let (scale, codes) = VectorStore.quantize([0.5, 0.5, 0.5, 0.5])
        try first.put([(1, "x", scale, codes)])
        #expect(first.count == 1)
        #expect(try #require(VectorStore.open(url, signature: "a", dimensions: 4)).count == 1)
        #expect(try #require(VectorStore.open(url, signature: "b", dimensions: 4)).count == 0)
    }

    @Test func aNewVectorFileOrSignatureGetsANewEpoch() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "rick-vec-\(UUID().uuidString).sqlite")
        defer { VectorStore.removeFiles(url) }
        let first = try #require(VectorStore.open(url, signature: "a", dimensions: 4))
        let epoch = first.epoch
        #expect(!epoch.isEmpty)
        #expect(try #require(VectorStore.open(url, signature: "a", dimensions: 4)).epoch == epoch)
        #expect(try #require(VectorStore.open(url, signature: "b", dimensions: 4)).epoch != epoch)
    }

    @Test func aMatrixReadFromStoredBytesScoresLikeOneBuiltFromCodes() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "rick-vec-\(UUID().uuidString).sqlite")
        defer { VectorStore.removeFiles(url) }
        let store = try #require(VectorStore.open(url, signature: "a", dimensions: 4))
        let rows: [[Float]] = [[1, 0, 0, 0], [0.6, 0.8, 0, 0], [-0.5, 0.5, 0.5, -0.5]]
        var built = VectorMatrix(dimensions: 4)
        for (i, row) in rows.enumerated() {
            let q = VectorStore.quantize(row)
            try store.put([(Int64(i + 1), "n\(i)", q.scale, q.codes)])
            built.append(id: Int64(i + 1), scale: q.scale, codes: q.codes)
        }
        let loaded = try store.loadMatrix()
        #expect(loaded.ids == built.ids)
        #expect(loaded.scores(for: [0.6, 0.8, 0, 0]) == built.scores(for: [0.6, 0.8, 0, 0]))
    }

    @Test func theScanMatchesExactCosinesAndKeepsRowOrder() throws {
        var matrix = VectorMatrix(dimensions: 4)
        let rows: [[Float]] = [[1, 0, 0, 0], [0.6, 0.8, 0, 0], [0, 0, 0, 1], [-0.5, 0.5, 0.5, -0.5]]
        for (i, row) in rows.enumerated() { let q = VectorStore.quantize(row); matrix.append(id: Int64(i + 10), scale: q.scale, codes: q.codes) }
        let scores = matrix.scores(for: [0.6, 0.8, 0, 0])
        for (got, row) in zip(scores, rows) { #expect(abs(got - (0.6 * row[0] + 0.8 * row[1])) < 0.01) }
        #expect(matrix.ids == [10, 11, 12, 13])
    }

    @Test func fusionKeepsNameHitsFirstAndLetsMeaningHitsInBeforeTheCut() {
        func hit(_ name: String) -> FileHit { FileHit(path: "/h/" + name, name: name, isDirectory: false, size: 1, modified: Date(), score: 0) }
        let lexical = (1...30).map { hit("w\($0)") }
        let fused = FileIndex.fuse(lexical, [hit("w5"), hit("m1"), hit("m2")], limit: 32)
        #expect(fused.map(\.name).first == "w5")
        #expect(fused.map(\.name).suffix(2) == ["m1", "m2"])
        #expect(fused.count == 32)
        #expect(FileIndex.fuse(lexical, [hit("w30"), hit("m1")], limit: 3).map(\.name) == ["w1", "w2", "w3"])
        #expect(FileIndex.fuse([], [hit("m1"), hit("m2")], limit: 5).map(\.name) == ["m1", "m2"])
    }
}

extension FakeEmbedder { func setInstallable(_ value: Bool) { installable = value } }
