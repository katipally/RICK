import CoreGraphics
import Foundation
import GRDB
import ImageIO
import RHome
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import RTimeline

/// An epoch hour, so the first window starts here.
private let hour0 = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3_600

private final class FakeModel: DigestModel {
    private struct State {
        var reads: [String] = []
        var merges = 0
        var unavailable: String?
        var busy = false
        var failing = false
        var sees = false
        var failingCaptions = false
        var described: [String] = []
    }

    private let state = Mutex(State())
    let chunkCharacters: Int
    /// What a chunk yields, keyed on the chunk text.
    private let script: @Sendable (String) -> DigestRead
    /// What a picture yields, keyed on its window title.
    private let pictures: @Sendable (String) -> String

    init(chunkCharacters: Int = 2_000, script: @escaping @Sendable (String) -> DigestRead = { _ in DigestRead(summary: "Worked on the budget.", topics: ["budget"], items: []) },
         pictures: @escaping @Sendable (String) -> String = { _ in "A video player showing a mountain bike race." }) {
        self.chunkCharacters = chunkCharacters
        self.script = script
        self.pictures = pictures
    }

    var seesImages: Bool { get { state.withLock(\.sees) } set { state.withLock { $0.sees = newValue } } }
    var failingCaptions: Bool { get { state.withLock(\.failingCaptions) } set { state.withLock { $0.failingCaptions = newValue } } }
    /// The window title of each picture the model was shown, in order.
    var described: [String] { state.withLock(\.described) }

    func caption(_ image: CGImage, app: String, title: String) async throws -> String {
        if state.withLock({ $0.failingCaptions }) { throw CocoaError(.fileReadUnknown) }
        state.withLock { $0.described.append(title) }
        return pictures(title)
    }

    var unavailable: String? { get { state.withLock(\.unavailable) } set { state.withLock { $0.unavailable = newValue } } }
    var isBusy: Bool { get { state.withLock(\.busy) } set { state.withLock { $0.busy = newValue } } }
    var failing: Bool { get { state.withLock(\.failing) } set { state.withLock { $0.failing = newValue } } }
    var reads: [String] { state.withLock(\.reads) }
    var merges: Int { state.withLock(\.merges) }

    func read(_ chunk: String, window: DateInterval) async throws -> DigestRead {
        if state.withLock({ $0.failing }) { throw CocoaError(.fileReadUnknown) }
        state.withLock { $0.reads.append(chunk) }
        return script(chunk)
    }

    func merge(_ summaries: [String]) async throws -> String {
        state.withLock { $0.merges += 1 }
        return summaries.joined(separator: " + ")
    }
}

private final class Rig: Sendable {
    let store: TimelineStore
    let directory: URL
    let clock = Mutex(hour0 + 2 * hour)
    let settings = Mutex({ () -> RickSettings in var s = RickSettings(); s.timelineEnabled = true; return s }())
    let power = Mutex(PowerState())

    init(embedder: MemoryEmbedder? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("digest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = TimelineStore(database: try .inMemory(), directory: directory, embedder: embedder)
    }

    func service(_ model: FakeModel, limits: DigestLimits = DigestLimits(), stuck: StuckDetector.Limits = StuckDetector.Limits()) -> DigestService {
        DigestService(store: store, model: model, settings: { [self] in settings.withLock { $0 } }, power: { [self] in power.withLock { $0 } }, now: { [self] in clock.withLock { $0 } },
                      limits: limits, stuck: stuck, ownBundleID: "com.rick.app")
    }

    /// A closed segment with one frame per text, a minute apart from `start`. Returns the segment and its frame ids.
    @discardableResult
    func segment(app: String = "Notes", bundle: String? = nil, title: String = "Plan", url: String? = nil, at start: Date, minutes: Double = 5, texts: [String], picture: Bool = false) async throws -> (id: Int64, frames: [Int64]) {
        let id = try await store.openSegment(NewSegment(bundleID: bundle ?? "com.test.\(app.lowercased())", appName: app, windowTitle: title, url: url, displayID: 1, start: start))
        var frames: [Int64] = []
        for (offset, text) in texts.enumerated() {
            let time = start + Double(offset) * 60
            let path = "\(TimelineStore.dayFolder(for: time))/\(Int(time.timeIntervalSince1970 * 1000)).heic"
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if picture { writePicture(url) } else { FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)) }
            frames.append(try await store.insertFrame(NewFrame(time: time, segmentID: id, trigger: "t", text: text, textSource: .ax, width: 10, height: 10, still: path)))
        }
        try await store.closeSegment(id, end: start + minutes * 60, digest: texts.joined(separator: "\n"))
        return (id, frames)
    }

    func count(_ table: String) async throws -> Int { try await store.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 } }
    func cursor() async throws -> Int64? { try await store.digestCursor() }
}

private func writePicture(_ url: URL) {
    let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
}

private func candidate(_ kind: DigestItem.Kind = .deadline, _ text: String, quote: String, confidence: Double = 0.9, due: String = "") -> DigestCandidate {
    DigestCandidate(kind: kind, text: text, quote: quote, confidence: confidence, due: due)
}

private func segment(_ lines: [String]) -> SourceSegment {
    SourceSegment(id: 7, bundleID: "com.test.notes", appName: "Notes", windowTitle: "Plan", start: hour0, end: hour0 + 60, lines: lines, frames: lines.indices.map { Int64(100 + $0) },
                  times: lines.indices.map { Int64(1_000 * $0) })
}

// MARK: Chunking

@Test func chunksHoldWholeLinesWithinTheBudgetAndKeepEveryLine() {
    let lines = (0..<40).map { "line number \($0) with some words" }
    let chunks = DigestGrounding.chunks(of: [segment(lines), segment(["tail line"])], within: 300)
    #expect(chunks.count > 1)
    #expect(chunks.allSatisfy { $0.text.count <= 300 && $0.text.hasPrefix("## Notes - Plan\n") })
    let seen = chunks.flatMap { $0.text.split(separator: "\n") }.filter { !$0.hasPrefix("##") }.map(String.init)
    #expect(seen == lines + ["tail line"])
}

@Test func aLineLongerThanAChunkIsSplitNotDropped() {
    let long = String(repeating: "abcdefghij", count: 60)
    let chunks = DigestGrounding.chunks(of: [segment([long])], within: 250)
    #expect(chunks.allSatisfy { $0.text.count <= 250 })
    #expect(chunks.flatMap { $0.text.split(separator: "\n") }.filter { !$0.hasPrefix("##") }.joined() == long)
    #expect(DigestGrounding.chunks(of: [], within: 250).isEmpty)
}

// MARK: Grounding

@Test func aQuoteMustAppearInTheSegmentIgnoringCaseAccentsAndSpacing() {
    let notes = segment(["Send the Résumé to Maria", "by Friday noon", "unrelated"])
    let found = notes.locate("send  the resume to maria\nby friday")
    #expect(found?.quote == "Send the Résumé to Maria by Friday")
    #expect(found?.frameID == 100)
    #expect(notes.locate("by friday noon unrelated")?.frameID == 101)
    #expect(notes.locate("send the invoice to maria") == nil)
    #expect(notes.locate("short") == nil)
}

@Test func onlyItemsWhoseQuoteAndWordsAreOnTheScreenSurviveGrounding() throws {
    let rig = try Rig()
    let service = rig.service(FakeModel())
    let notes = segment(["Budget review is due 2026-12-01", "Ask Maria Lopez about the budget numbers", "api_key = sk-live-abcdefghijklmnopqrstuvwxyz0123"])
    let chunk = DigestChunk(text: "", segments: [7])
    let read = DigestRead(summary: "", topics: [], items: [
        candidate(.deadline, "Budget review is due", quote: "Budget review is due 2026-12-01", due: "2026-12-01"),
        candidate(.person, "Maria Lopez knows the numbers", quote: "Ask Maria Lopez about the budget numbers"),
        candidate(.promise, "Call the landlord tomorrow", quote: "Call the landlord tomorrow"),
        candidate(.openLoop, "Send invoices to the clients", quote: "Ask Maria Lopez about the budget numbers"),
        candidate(.other, "Rotate the key", quote: "api_key = sk-live-abcdefghijklmnopqrstuvwxyz0123"),
        candidate(.project, "Budget numbers", quote: "budget numbers", confidence: 0.1),
        candidate(.project, "Budget numbers", quote: "numbers")
    ])
    let items = service.grounded([(read, chunk)], in: [notes], window: 0)
    #expect(Set(items.map(\.text)) == ["Budget review is due", "Maria Lopez knows the numbers"])
    let deadline = try #require(items.first { $0.kind == .deadline })
    #expect(deadline.quote == "Budget review is due 2026-12-01" && deadline.frameID == 100 && deadline.segmentID == 7 && deadline.bundleID == "com.test.notes")
    #expect(deadline.due != nil)
    #expect(items.map(\.id).count == Set(items.map(\.id)).count)
}

@Test func anItemIdIsStableForTheSameHourKindAndWords() {
    let a = TimelineStore.itemID(window: 5, kind: .promise, text: "Send the report!")
    #expect(a == TimelineStore.itemID(window: 5, kind: .promise, text: "send  the report"))
    #expect(a != TimelineStore.itemID(window: 6, kind: .promise, text: "Send the report"))
    #expect(a != TimelineStore.itemID(window: 5, kind: .deadline, text: "Send the report"))
}

// MARK: The pass

@Test func aPassStoresTheHourAndAFinishedHourIsNeverReadTwice() async throws {
    let rig = try Rig()
    let model = FakeModel { _ in DigestRead(summary: "Planned the budget.", topics: ["budget", "Budget"], items: [candidate(.deadline, "Budget review is due", quote: "Budget review is due Friday", due: "2026-12-01")]) }
    let (segmentID, frames) = try await rig.segment(at: hour0 + 60, texts: ["Notes", "Budget review is due Friday"])
    let service = rig.service(model)
    let stream = service.newItems()
    let received = Mutex<[DigestItem]>([])
    let reader = Task { for await batch in stream { received.withLock { $0 = batch }; break } }

    #expect(await service.runPass() == .done(windows: 1, items: 1))
    await reader.value
    let first = received.withLock { $0 }
    #expect(first.count == 1 && first[0].frameID == frames[1] && first[0].segmentID == segmentID)
    #expect(try await rig.cursor() == TimelineStore.millis(hour0) + 3_600_000)

    let digests = try await service.digests(in: DateInterval(start: hour0, duration: hour))
    #expect(digests.count == 1 && digests[0].summary == "Planned the budget." && digests[0].topics == ["budget"])
    #expect(digests[0].apps == [DigestApp(bundleID: "com.test.notes", name: "Notes", seconds: 300)])
    let items = try await service.items(since: hour0, kinds: [.deadline], minConfidence: 0.5)
    #expect(items.map(\.id) == first.map(\.id))
    #expect(try await service.items(since: hour0 + 2 * hour).isEmpty)
    #expect(try await service.items(since: hour0, kinds: [.person]).isEmpty)

    let reads = model.reads.count
    #expect(await service.runPass() == .idle)
    #expect(model.reads.count == reads)
    let again = NewDigest(start: TimelineStore.millis(hour0), summary: "other", topics: [], apps: [], items: first)
    #expect(try await rig.store.saveDigest(again, created: hour0) == nil)
    #expect(try await rig.count("digests") == 1)
    #expect(try await rig.count("digest_items") == 1)
}

@Test func anHourStillInsideItsGraceIsLeftAlone() async throws {
    let rig = try Rig()
    try await rig.segment(at: hour0 + 60, texts: ["Budget review"])
    rig.clock.withLock { $0 = hour0 + hour + 120 }
    let model = FakeModel()
    let service = rig.service(model)
    #expect(await service.runPass() == .idle)
    #expect(model.reads.isEmpty)
    rig.clock.withLock { $0 = hour0 + hour + 301 }
    #expect(await service.runPass() == .done(windows: 1, items: 0))
}

@Test func aPassResumesFromTheCursorAndCapsItsWork() async throws {
    let rig = try Rig()
    rig.clock.withLock { $0 = hour0 + 5 * hour }
    for h in 0..<3 { try await rig.segment(at: hour0 + Double(h) * hour + 60, texts: ["Budget notes for hour \(h)"]) }
    let model = FakeModel()
    let service = rig.service(model, limits: DigestLimits(windowsPerPass: 2))
    #expect(await service.runPass() == .done(windows: 2, items: 0))
    #expect(try await rig.cursor() == TimelineStore.millis(hour0) + 2 * 3_600_000)
    #expect(model.reads.count == 2)
    #expect(await service.runPass() == .done(windows: 1, items: 0))
    #expect(model.reads.count == 3 && model.reads[2].contains("hour 2"))
    #expect(try await rig.count("digests") == 3)

    let capped = try Rig()
    capped.clock.withLock { $0 = hour0 + 5 * hour }
    for h in 0..<3 { try await capped.segment(at: hour0 + Double(h) * hour + 60, texts: ["Budget notes for hour \(h)"]) }
    let one = capped.service(FakeModel(), limits: DigestLimits(windowsPerPass: 5, chunksPerPass: 1))
    #expect(await one.runPass() == .done(windows: 1, items: 0))
}

@Test func aLongHourIsChunkedMergedAndCappedPerWindow() async throws {
    let rig = try Rig()
    let lines = (0..<60).map { "Reviewing contract clause number \($0) in detail" }
    try await rig.segment(at: hour0 + 60, texts: lines)
    let model = FakeModel(chunkCharacters: 400) { _ in DigestRead(summary: "Read part.", topics: [], items: []) }
    let service = rig.service(model, limits: DigestLimits(chunksPerWindow: 3))
    #expect(await service.runPass() == .done(windows: 1, items: 0))
    #expect(model.reads.count == 3 && model.reads.allSatisfy { $0.count <= 400 })
    #expect(model.merges == 1)
    #expect(try await service.digests(in: DateInterval(start: hour0, duration: hour))[0].summary == "Read part. + Read part. + Read part.")
}

@Test func theModelOnlyRunsWhenAvailableIdleCoolAndNotOnTheSaverProfile() async throws {
    let rig = try Rig()
    try await rig.segment(at: hour0 + 60, texts: ["Budget review"])
    let model = FakeModel()
    let service = rig.service(model)

    model.unavailable = "Apple Intelligence is off"
    #expect(await service.runPass() == .skipped(.modelUnavailable))
    model.unavailable = nil
    model.isBusy = true
    #expect(await service.runPass() == .skipped(.busy))
    model.isBusy = false
    rig.power.withLock { $0.thermal = .serious }
    #expect(await service.runPass() == .skipped(.hot))
    rig.power.withLock { $0.thermal = .nominal; $0.lowPower = true }
    #expect(await service.runPass() == .skipped(.saver))
    rig.settings.withLock { $0.timelinePowerProfile = .saver }
    rig.power.withLock { $0 = PowerState() }
    #expect(await service.runPass() == .skipped(.saver))
    rig.settings.withLock { $0.timelinePowerProfile = .performance }
    rig.power.withLock { $0.lowPower = true }
    #expect(await service.runPass() != .skipped(.saver))
    #expect(try await rig.cursor() != nil)
}

@Test func nothingIsReadWhileTimeTravelOrTheDigestIsOffAndNothingIsStoredWithoutAModel() async throws {
    let rig = try Rig()
    try await rig.segment(at: hour0 + 60, texts: ["Budget review"])
    let model = FakeModel()
    let service = rig.service(model)
    rig.settings.withLock { $0.timelineEnabled = false }
    #expect(await service.runPass() == .skipped(.off))
    rig.settings.withLock { $0.timelineEnabled = true; $0.timelineDigest = false }
    #expect(await service.runPass() == .skipped(.off))
    rig.settings.withLock { $0.timelineDigest = true }
    model.unavailable = "not ready"
    #expect(await service.runPass() == .skipped(.modelUnavailable))
    #expect(model.reads.isEmpty)
    #expect(try await rig.count("digests") == 0)
    #expect(try await rig.cursor() == nil)
}

@Test func aChatTurnThatStartsMidPassStopsItBetweenChunksWithoutMovingTheCursor() async throws {
    let rig = try Rig()
    try await rig.segment(at: hour0 + 60, texts: (0..<40).map { "Reviewing contract clause number \($0) in detail" })
    let holder = Mutex<FakeModel?>(nil)
    let model = FakeModel(chunkCharacters: 400) { _ in
        holder.withLock { $0 }?.isBusy = true
        return DigestRead(summary: "Part.", topics: [], items: [])
    }
    holder.withLock { $0 = model }
    let service = rig.service(model)
    #expect(await service.runPass() == .skipped(.busy))
    #expect(model.reads.count == 1)
    #expect(try await rig.cursor() == nil)
    #expect(try await rig.count("digests") == 0)
    model.isBusy = false
    holder.withLock { $0 = nil }
    #expect(await service.runPass() == .done(windows: 1, items: 0))
}

@Test func aFailingHourIsRetriedThenSkippedForGood() async throws {
    let rig = try Rig()
    try await rig.segment(at: hour0 + 60, texts: ["Budget review"])
    let model = FakeModel()
    model.failing = true
    let service = rig.service(model, limits: DigestLimits(attempts: 2))
    #expect(await service.runPass() == .skipped(.failed))
    #expect(try await rig.cursor() == nil)
    #expect(await service.runPass() == .idle)
    #expect(try await rig.cursor() == TimelineStore.millis(hour0) + 3_600_000)
    #expect(try await rig.count("digests") == 0)
}

@Test func anOpenSegmentHoldsItsHourBackUntilItCloses() async throws {
    let rig = try Rig()
    let open = try await rig.store.openSegment(NewSegment(bundleID: "com.test.notes", appName: "Notes", windowTitle: "Plan", displayID: 1, start: hour0 + 3_000))
    rig.clock.withLock { $0 = hour0 + hour + 400 }
    _ = try await rig.store.insertFrame(NewFrame(time: hour0 + 3_000, segmentID: open, trigger: "t", text: "Budget review", textSource: .ax, width: 1, height: 1, still: "d/x.heic"))
    try await rig.store.closeSegment(open, end: hour0 + hour + 390, digest: "")
    let model = FakeModel()
    let service = rig.service(model)
    #expect(await service.runPass() == .idle)
    #expect(try await rig.cursor() == nil)
    try await rig.store.closeSegment(open, end: hour0 + hour + 390, digest: "Budget review")
    #expect(await service.runPass() == .done(windows: 1, items: 0))
}

@Test func excludedAppsPrivateWindowsAndGapsAreNeverRead() async throws {
    let rig = try Rig()
    try await rig.segment(app: "Vault", bundle: "com.test.vault", at: hour0 + 60, texts: ["Secret vault text"])
    try await rig.segment(app: "Safari", bundle: "com.apple.Safari", title: "Bank - Private Browsing", at: hour0 + 600, texts: ["Private page text"])
    try await rig.segment(app: "Rick", bundle: "com.rick.app", at: hour0 + 900, texts: ["Rick own window"])
    try await rig.segment(app: "Mail", bundle: "com.test.mail", at: hour0 + 1_200, texts: ["Visible mail text"])
    let gap = try await rig.store.openSegment(.gap("excluded", start: hour0 + 1_500))
    try await rig.store.closeSegment(gap, end: hour0 + 1_600, digest: "")
    rig.settings.withLock { $0.timelineExcludedApps = ["com.test.vault"] }
    let model = FakeModel()
    let service = rig.service(model)
    #expect(await service.runPass() == .done(windows: 1, items: 0))
    let text = model.reads.joined(separator: "\n")
    #expect(text.contains("Visible mail text"))
    #expect(!text.contains("Secret vault") && !text.contains("Private page") && !text.contains("Rick own"))
    let digest = try await service.digests(in: DateInterval(start: hour0, duration: hour))[0]
    #expect(digest.apps.map(\.bundleID) == ["com.test.mail"])
}

// MARK: Storage

@Test func digestsFollowEveryDeletePathAndRetention() async throws {
    let rig = try Rig()
    let service = rig.service(FakeModel { _ in DigestRead(summary: "Budget planning.", topics: [], items: [candidate(.promise, "Send budget to Maria", quote: "Send budget to Maria")]) })
    rig.clock.withLock { $0 = hour0 + 6 * hour }
    var segments: [Int64] = []
    for h in 0..<4 { segments.append(try await rig.segment(at: hour0 + Double(h) * hour + 60, texts: ["Send budget to Maria"]).id) }
    #expect(await service.runPass() == .done(windows: 2, items: 2))
    #expect(await service.runPass() == .done(windows: 2, items: 2))
    #expect(try await rig.count("digests") == 4)
    #expect(try await rig.count("digest_items") == 4)
    #expect(try await rig.count("digests_fts") == 4)

    let range = DateInterval(start: hour0 + 100, end: hour0 + 200)
    let report = try await rig.store.delete(in: range)
    #expect(report.digests == 1)
    #expect(try await rig.count("digests") == 3)
    #expect(try await rig.count("digest_items") == 3)

    let removed = try await rig.store.deleteSegment(segments[1])
    #expect(removed.digests == 1)
    #expect(try await rig.count("digests") == 2)

    try await rig.store.enforceRetention(days: 1, now: hour0 + 3 * hour + 86_400 + 30)
    #expect(try await rig.count("digests") == 1)
    let left = try await service.digests(in: DateInterval(start: hour0, duration: 10 * hour))
    #expect(left.count == 1 && left[0].start == hour0 + 3 * hour)
    #expect(try await rig.count("digest_items") == 1)

    let report2 = try await rig.store.enforceRetention(days: 1, now: hour0 + 10 * hour + 86_400)
    #expect(report2.digests == 1)
    #expect(try await rig.count("digests") == 0)
    #expect(try await rig.count("digest_items") == 0)
    #expect(try await rig.count("digests_fts") == 0)
    let straggler = try await rig.store.items(since: hour0)
    #expect(straggler.isEmpty)
}

@Test func deletingASegmentCascadesItsItemsAndAFrameLeavesTheItemWithoutOne() async throws {
    let rig = try Rig()
    let (segmentID, frames) = try await rig.segment(at: hour0 + 60, texts: ["Send budget to Maria"])
    let item = DigestItem(id: "a", kind: .promise, text: "Send budget", quote: "Send budget to Maria", confidence: 0.9, segmentID: segmentID, frameID: frames[0], bundleID: "b", appName: "A", time: hour0 + 60)
    _ = try await rig.store.saveDigest(NewDigest(start: TimelineStore.millis(hour0), summary: "s", topics: [], apps: [], items: [item]), created: hour0)
    try await rig.store.database.writer.write { try $0.execute(sql: "DELETE FROM frames WHERE id = ?", arguments: [frames[0]]) }
    #expect(try await rig.store.items(since: hour0).first?.frameID == nil)
    try await rig.store.database.writer.write { try $0.execute(sql: "DELETE FROM segments WHERE id = ?", arguments: [segmentID]) }
    #expect(try await rig.count("digest_items") == 0)
}

@Test func theSummaryMakesItsHourSearchable() async throws {
    let rig = try Rig()
    let (segmentID, _) = try await rig.segment(at: hour0 + 60, texts: ["spreadsheet cells", "numbers everywhere"])
    try await rig.segment(app: "Safari", at: hour0 + 2 * hour, texts: ["unrelated page"])
    #expect(try await rig.store.search("quarterly forecast", from: nil, to: nil, app: nil, limit: 5).hits.isEmpty)
    _ = try await rig.store.saveDigest(NewDigest(start: TimelineStore.millis(hour0), summary: "Drafted the quarterly forecast.", topics: ["forecast"], apps: [], items: []), created: hour0)
    let hits = try await rig.store.search("quarterly forecast", from: nil, to: nil, app: nil, limit: 5).hits
    #expect(hits.map(\.segmentID) == [segmentID])
    #expect(try await rig.store.search("quarterly forecast", from: nil, to: nil, app: "Safari", limit: 5).hits.isEmpty)
}

@Test func theMigrationCreatesTheDigestTablesAndIndexes() async throws {
    let rig = try Rig()
    let names = try await rig.store.database.writer.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE name LIKE 'digest%'") }
    #expect(Set(names).isSuperset(of: ["digests", "digest_items", "digest_cursor", "digests_fts", "digest_items_ts", "digest_items_digest", "digest_items_segment", "digest_items_frame"]))
}

// MARK: Captions

private let longText = String(repeating: "Quarterly planning notes with plenty of words to read. ", count: 6)

private func caption(_ rig: Rig, _ id: Int64) async throws -> String? {
    try await rig.store.database.writer.read { try String?.fetchOne($0, sql: "SELECT caption FROM segments WHERE id = ?", arguments: [id]) ?? nil }
}

@Test func aSegmentWithLittleTextIsDescribedOnceAndTheCaptionFeedsTheDigestFactsSearchAndMeaning() async throws {
    let embedded = Mutex<[String]>([])
    let rig = try Rig(embedder: MemoryEmbedder(revision: "r1") { text in embedded.withLock { $0.append(text) }; return [1, 0, 0] })
    let (video, frames) = try await rig.segment(title: "Race", at: hour0 + 60, texts: ["Player"], picture: true)
    let (notes, _) = try await rig.segment(title: "Plan", at: hour0 + 900, texts: [longText], picture: true)
    let model = FakeModel(script: { _ in DigestRead(summary: "Watched a video.", topics: [], items: [candidate(.project, "Mountain bike race video", quote: "mountain bike race")]) })
    model.seesImages = true
    let service = rig.service(model)

    #expect(await service.runPass() == .done(windows: 1, items: 1))
    #expect(model.described == ["Race"])
    #expect(try await caption(rig, video) == "A video player showing a mountain bike race.")
    #expect(try await caption(rig, notes) == nil)
    let item = try #require(try await service.items(since: hour0).first)
    #expect(item.segmentID == video && item.frameID == frames[0] && item.quote == "mountain bike race")
    #expect(model.reads.joined().contains("Screenshot: A video player showing a mountain bike race."))
    #expect(embedded.withLock { $0.last } == "Player\nA video player showing a mountain bike race.")
    #expect(try await rig.count("segment_vectors") == 1)

    #expect(await service.runPass() == .idle)
    #expect(model.described == ["Race"])
    let hits = try await rig.store.search("mountain bike", from: nil, to: nil, app: nil, limit: 5).hits
    #expect(hits.first?.segmentID == video && hits[0].snippet.contains("mountain bike race"))
    #expect(try await rig.store.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM segments_fts WHERE segments_fts MATCH 'mountain'") } == 1)
    try await rig.store.deleteSegment(video)
    #expect(try await rig.count("segment_vectors") == 0)
    #expect(try await rig.store.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM segments_fts WHERE segments_fts MATCH 'mountain'") } == 0)
}

@Test func aCaptionAloneMakesTheSegmentReadableAndBackfillEmbedsIt() async throws {
    let rig = try Rig(embedder: MemoryEmbedder(revision: "r1") { _ in [1, 0, 0] })
    let (id, _) = try await rig.segment(at: hour0 + 60, texts: [""], picture: true)
    try await rig.store.setCaption(id, "A design canvas with a logo.")
    #expect(try await rig.store.segmentsMissingVector(revision: "r2", limit: 5).map(\.digest) == ["A design canvas with a logo."])
    let read = try await rig.store.readDigestWindow(from: TimelineStore.millis(hour0), to: TimelineStore.millis(hour0) + 3_600_000, now: hour0 + 2 * hour, maxCharacters: 1_000, perSegment: 500, allowed: { _, _, _ in true })
    #expect(read.segments.map(\.lines) == [["Screenshot: A design canvas with a logo."]])
}

@Test func theLongestThinSegmentsComeFirstUpToTheCapAndShortOnesAreLeftAlone() async throws {
    let rig = try Rig()
    for (offset, minutes) in [(0.0, 2.0), (1, 9), (2, 7), (3, 4), (4, 0.1), (5, 3)] {
        try await rig.segment(title: "S\(Int(minutes * 10))", at: hour0 + 60 + offset * 600, minutes: minutes, texts: ["x"], picture: true)
    }
    let model = FakeModel()
    model.seesImages = true
    _ = await rig.service(model, limits: DigestLimits(captionsPerWindow: 3)).runPass()
    #expect(model.described == ["S90", "S70", "S40"])
}

@Test func picturesTheRulesRefuseAreNeverShownToTheModelAndAreNotAskedAgain() async throws {
    let rig = try Rig()
    let vault = try await rig.segment(app: "Vault", bundle: "com.test.vault", at: hour0 + 60, texts: ["x"], picture: true).id
    let incognito = try await rig.segment(app: "Safari", bundle: "com.apple.Safari", title: "Bank - Private Browsing", at: hour0 + 600, texts: ["x"], picture: true).id
    let masked = try await rig.segment(title: "Card", at: hour0 + 1_200, texts: ["Card [redacted]"], picture: true).id
    let stream = try await rig.segment(app: "TV", bundle: "com.apple.TV", title: "Show", at: hour0 + 1_800, texts: ["x"], picture: true).id
    let site = try await rig.segment(app: "Safari", bundle: "com.apple.Safari", title: "Home", url: "https://www.netflix.com/browse", at: hour0 + 2_400, texts: ["x"], picture: true).id
    let own = try await rig.segment(app: "Rick", bundle: "com.rick.app", at: hour0 + 3_000, texts: ["x"], picture: true).id
    let bare = try await rig.segment(title: "Gone", at: hour0 + 3_300, texts: ["x"]).id
    try await rig.store.database.writer.write { try $0.execute(sql: "DELETE FROM frames WHERE segment_id = ?", arguments: [bare]) }
    rig.settings.withLock { $0.timelineExcludedApps = ["com.test.vault"] }
    let model = FakeModel()
    model.seesImages = true
    let service = rig.service(model)
    _ = await service.runPass()
    #expect(model.described.isEmpty)
    for id in [vault, incognito, masked, stream, site, own, bare] { #expect(try await caption(rig, id) == "") }
    _ = await service.runPass()
    #expect(model.described.isEmpty)
}

@Test func theBlockerSettingAndTheModelsEyesKeepCaptionsFromHappening() async throws {
    let rig = try Rig()
    let id = try await rig.segment(at: hour0 + 60, texts: ["x"], picture: true).id
    let model = FakeModel()
    let service = rig.service(model)

    model.seesImages = false
    _ = await service.runPass()
    #expect(model.described.isEmpty)
    model.seesImages = true
    rig.settings.withLock { $0.timelineCaptions = false }
    _ = await service.runPass()
    #expect(model.described.isEmpty)
    rig.settings.withLock { $0.timelineCaptions = true }
    model.isBusy = true
    #expect(await service.runPass() == .skipped(.busy))
    model.isBusy = false
    rig.settings.withLock { $0.timelineDigest = false }
    #expect(await service.runPass() == .skipped(.off))
    rig.power.withLock { $0.thermal = .serious }
    rig.settings.withLock { $0.timelineDigest = true }
    #expect(await service.runPass() == .skipped(.hot))
    #expect(model.described.isEmpty)
    #expect(try await caption(rig, id) == nil)
}

@Test func aFailingPictureLeavesTheHourReadableAndTheSegmentUndescribed() async throws {
    let rig = try Rig()
    let id = try await rig.segment(at: hour0 + 60, texts: ["Budget review"], picture: true).id
    let model = FakeModel()
    model.seesImages = true
    model.failingCaptions = true
    #expect(await rig.service(model).runPass() == .done(windows: 1, items: 0))
    #expect(try await caption(rig, id) == nil)
    #expect(model.reads.count == 1)
}

@Test func aCaptionIsRedactedCappedAndDroppedWhenItLooksLikeASecret() async throws {
    let rig = try Rig()
    let mail = try await rig.segment(title: "Mail", at: hour0 + 60, texts: ["x"], picture: true).id
    let long = try await rig.segment(title: "Long", at: hour0 + 600, texts: ["x"], picture: true).id
    let key = try await rig.segment(title: "Key", at: hour0 + 1_200, texts: ["x"], picture: true).id
    rig.settings.withLock { $0.timelineRedactEmails = true }
    let model = FakeModel(pictures: {
        switch $0 {
        case "Mail": "A mail to  ana@example.com\n about lunch."
        case "Long": String(repeating: "word ", count: 200)
        default: "A login form where the password is hunter2"
        }
    })
    model.seesImages = true
    _ = await rig.service(model, limits: DigestLimits(captionCharacters: 40)).runPass()
    #expect(try await caption(rig, mail) == "A mail to [redacted] about lunch.")
    #expect(try await caption(rig, long)?.count == 40)
    #expect(try await caption(rig, key) == "")
}

@Test func deletingFramesInsideASegmentDropsItsCaptionSoItIsNotKeptAboutWhatWasDeleted() async throws {
    let rig = try Rig()
    let (id, _) = try await rig.segment(at: hour0 + 60, minutes: 5, texts: ["a", "b", "c"], picture: true)
    try await rig.store.setCaption(id, "A mountain bike race.")
    try await rig.store.delete(in: DateInterval(start: hour0 + 60, end: hour0 + 100))
    #expect(try await caption(rig, id) == nil)
    #expect(try await rig.store.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM segments_fts WHERE segments_fts MATCH 'mountain'") } == 0)
}

@Test func theCaptionMigrationKeepsAnExistingDatabaseAndIndexesNewCaptions() throws {
    let queue = try DatabaseQueue()
    try TimelineDatabase.migrator.migrate(queue, upTo: "v4_digests")
    try queue.write { try $0.execute(sql: "INSERT INTO segments (bundle_id, app_name, display_id, start_ts, end_ts, digest) VALUES ('a', 'A', 1, 1, 2, 'old text')") }
    try TimelineDatabase.migrator.migrate(queue)
    func matches(_ word: String) throws -> Int { try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM segments_fts WHERE segments_fts MATCH ?", arguments: [word]) ?? 0 } }
    #expect(try queue.read { try String.fetchAll($0, sql: "SELECT digest FROM segments") } == ["old text"])
    #expect(try queue.read { try String?.fetchOne($0, sql: "SELECT caption FROM segments") ?? "none" } == nil)
    try queue.write { try $0.execute(sql: "UPDATE segments SET caption = 'sunset photo' WHERE id = 1") }
    #expect(try matches("sunset") == 1)
    try queue.write { try $0.execute(sql: "UPDATE segments SET caption = 'harbor' WHERE id = 1") }
    #expect(try matches("sunset") == 0 && matches("harbor") == 1)
    try queue.write { try $0.execute(sql: "DELETE FROM segments") }
    #expect(try matches("harbor") == 0)
}

// MARK: Stuck signal

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

@Test func theSameErrorSeenAgainSignalsOnceWithItsCount() {
    var detector = StuckDetector(limits: .init(repeats: 3, window: 600, spacing: 30, cooldown: 900))
    let error = "error: cannot find 'widget' in scope at line 41"
    #expect(detector.observe("main.swift\n\(error)", bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0).isEmpty)
    #expect(detector.observe("main.swift\n" + error.replacingOccurrences(of: "41", with: "58"), bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 60).isEmpty)
    let signals = detector.observe(error, bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 120)
    #expect(signals.count == 1 && signals[0].count == 3 && signals[0].first == t0 && signals[0].appName == "Xcode")
    #expect(signals[0].quote == error)
    #expect(detector.observe(error, bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 180).isEmpty)
    #expect(detector.observe(error, bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 1_000).isEmpty)
    #expect(detector.observe(error, bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 1_040).isEmpty)
    #expect(detector.observe(error, bundleID: "com.apple.dt.Xcode", appName: "Xcode", at: t0 + 1_080).count == 1)
}

@Test func sightingsOutsideTheWindowTooCloseOrInAnotherAppDoNotAdd() {
    var detector = StuckDetector(limits: .init(repeats: 3, window: 600, spacing: 30, cooldown: 900))
    let error = "Permission denied while writing /tmp/out"
    for offset in [0.0, 5, 10, 15] { #expect(detector.observe(error, bundleID: "a", appName: "A", at: t0 + offset).isEmpty) }
    #expect(detector.observe(error, bundleID: "b", appName: "B", at: t0 + 60).isEmpty)
    #expect(detector.observe(error, bundleID: "a", appName: "A", at: t0 + 700).isEmpty)
    #expect(detector.observe(error, bundleID: "a", appName: "A", at: t0 + 800).isEmpty)
    #expect(detector.observe(error, bundleID: "a", appName: "A", at: t0 + 900).count == 1)
}

@Test func httpErrorsKeepTheirStatusAndCleanRunsAreNotErrors() {
    #expect(StuckDetector.errorLines(in: "GET /api/items HTTP 503 Service Unavailable\nResponse 404 Not Found\nstatus: 200 OK", limit: 8).count == 2)
    #expect(StuckDetector.signature(of: "HTTP 503 Service Unavailable at 12:01") == "http 503")
    #expect(StuckDetector.signature(of: "Error: timed out after 30s") == StuckDetector.signature(of: "error: timed out after 45s"))
    #expect(StuckDetector.errorLines(in: "Build succeeded with 0 errors\nNo errors found\nerrors: 0\nWelcome to the error handling guide", limit: 8).isEmpty)
    #expect(StuckDetector.errorLines(in: "Process finished with exit code 1\nexit code 0", limit: 8) == ["Process finished with exit code 1"])
    #expect(StuckDetector.errorLines(in: "bash: foo: command not found", limit: 8).count == 1)
}

@Test func theTrackedErrorsStayBounded() {
    var detector = StuckDetector(limits: .init(repeats: 3, window: 600, spacing: 30, cooldown: 900, tracked: 8, perFrame: 8))
    for index in 0..<200 { _ = detector.observe("error: unique failure kind \(String(repeating: "x", count: index % 7 + 1)) \(index)abc", bundleID: "a", appName: "A", at: t0 + Double(index)) }
    for index in 0..<200 { _ = detector.observe("error: variant \(Character(UnicodeScalar(97 + index % 26)!))\(Character(UnicodeScalar(97 + index / 26 % 26)!)) failed", bundleID: "a", appName: "A", at: t0 + 300 + Double(index)) }
    #expect(detector.trackedCount <= 8 + 8)
}

@Test func whatAnAppExcludedSinceTheHourWasReadLeftBehindIsNeverHandedOn() async throws {
    let rig = try Rig()
    let model = FakeModel { _ in DigestRead(summary: "Planned the budget.", topics: ["budget"], items: [candidate(.deadline, "Budget review is due", quote: "Budget review is due Friday", due: "2026-12-01")]) }
    try await rig.segment(at: hour0 + 60, texts: ["Notes", "Budget review is due Friday"])
    let service = rig.service(model)
    #expect(await service.runPass() == .done(windows: 1, items: 1))
    let window = DateInterval(start: hour0, duration: hour)
    #expect(try await service.items(since: hour0).count == 1)
    #expect(try await service.digests(in: window).count == 1)

    rig.settings.withLock { $0.timelineExcludedApps = ["com.test.notes"] }
    #expect(try await service.items(since: hour0).isEmpty)
    #expect(try await service.digests(in: window).isEmpty, "the hour's summary may speak of the excluded app")
    rig.settings.withLock { $0.timelineExcludedApps = []; $0.sensitiveApps = ["com.test.notes"] }
    #expect(try await service.items(since: hour0).isEmpty)
    rig.settings.withLock { $0.sensitiveApps = [] }
    #expect(try await service.items(since: hour0).count == 1)
}

@Test func aStuckErrorInAnExcludedAppIsNotStreamed() async throws {
    let rig = try Rig()
    let service = rig.service(FakeModel(), stuck: .init(repeats: 2, window: 600, spacing: 10, cooldown: 900))
    let stream = service.newItems()
    let got = Mutex<[DigestItem]>([])
    let reader = Task { for await batch in stream { got.withLock { $0 += batch }; break } }
    func frame(_ bundle: String, _ at: TimeInterval) -> FrameObservation {
        FrameObservation(segmentID: 3, frameID: 9, bundleID: bundle, appName: "App", text: "npm ERR! build failed\nok", time: t0 + at)
    }
    rig.settings.withLock { $0.timelineExcludedApps = ["com.apple.Terminal"] }
    service.observe(frame("com.apple.Terminal", 0)); service.observe(frame("com.apple.Terminal", 20))
    service.observe(frame("com.apple.Xcode", 40)); service.observe(frame("com.apple.Xcode", 60))
    await reader.value
    #expect(got.withLock { $0.map(\.bundleID) } == ["com.apple.Xcode"])
}

@Test func theServiceStreamsAStuckErrorWithoutAModelAndRespectsTheSetting() async throws {
    let rig = try Rig()
    let model = FakeModel()
    let service = rig.service(model, stuck: .init(repeats: 2, window: 600, spacing: 10, cooldown: 900))
    let stream = service.newItems()
    let got = Mutex<[DigestItem]>([])
    let reader = Task { for await batch in stream { got.withLock { $0 += batch }; break } }
    func frame(_ at: TimeInterval) -> FrameObservation {
        FrameObservation(segmentID: 3, frameID: 9, bundleID: "com.apple.Terminal", appName: "Terminal", text: "npm ERR! build failed\nok", time: t0 + at)
    }
    rig.settings.withLock { $0.timelineDigest = false }
    service.observe(frame(0)); service.observe(frame(20))
    rig.settings.withLock { $0.timelineDigest = true }
    service.observe(frame(40))
    service.observe(frame(60))
    await reader.value
    let item = try #require(got.withLock { $0.first })
    #expect(item.kind == .error && item.count == 2 && item.appName == "Terminal" && item.segmentID == 3 && item.frameID == 9 && item.id.hasPrefix("stuck-"))
    #expect(item.quote == "npm ERR! build failed")
    #expect(model.reads.isEmpty)
}
