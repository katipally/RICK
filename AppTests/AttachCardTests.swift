@testable import Rick
import RHome
import AppKit
import CoreText
import ImageIO
import RChat
import RStore
import RTools
import Synchronization
import XCTest

@MainActor
final class AttachCardTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-attach-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func openCard() -> AttachCard {
        let card = AttachCard()
        card.open()
        return card
    }

    func testPicksStayInTheCardUntilAdd() async throws {
        let card = openCard()
        await card.take([try file("a.txt", Data("hello".utf8))])
        XCTAssertEqual(card.picks.map(\.filename), ["a.txt"])
        XCTAssertTrue(card.canAdd)
    }

    func testUnreadableAndOversizedFilesFailInlineWhileTheRestLoad() async throws {
        let card = openCard()
        await card.take([try file("ok.txt", Data("fine".utf8)),
                   try file("big.txt", Data(count: 300_000)),
                   try file("bin.dat", Data([0xFF, 0xFE, 0x00]))])
        XCTAssertEqual(card.picks.map(\.filename), ["ok.txt"])
        XCTAssertTrue(card.error?.contains("big.txt") == true && card.error?.contains("bin.dat") == true)
        await card.take([try file("next.txt", Data("more".utf8))])
        XCTAssertNil(card.error)
    }

    func testALargeImageIsDownscaledToTheLimitAndEncodedAsJPEG() async throws {
        let (width, height) = (4000, 2000)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = root.appendingPathComponent("big.png")
        let png = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(png, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(png))

        let card = openCard()
        await card.take([url])
        let image = try XCTUnwrap(card.picks.first?.image)
        XCTAssertEqual(image.mediaType, "image/jpeg")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(Data(base64Encoded: image.base64Data)) as CFData, nil))
        let size = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(size[kCGImagePropertyPixelWidth] as? Int, Int(AttachmentLoader.maxImageDimension))
        XCTAssertEqual(size[kCGImagePropertyPixelHeight] as? Int, Int(AttachmentLoader.maxImageDimension) / 2)
    }

    func testClosingDiscardsPicksAndErrors() async throws {
        let card = openCard()
        await card.take([try file("a.txt", Data("x".utf8)), try file("b.dat", Data([0xFF, 0x00]))])
        card.close()
        XCTAssertFalse(card.isOpen)
        XCTAssertTrue(card.picks.isEmpty)
        XCTAssertNil(card.error)
        card.open()
        XCTAssertFalse(card.canAdd)
    }

    func testAClosedCardIgnoresLatePicks() async throws {
        let card = AttachCard()
        await card.take([try file("a.txt", Data("x".utf8))])
        XCTAssertFalse(card.canAdd)
    }

    func testRemoveDropsOnlyThatPick() async throws {
        let card = openCard()
        await card.take([try file("a.txt", Data("a".utf8)), try file("b.txt", Data("b".utf8))])
        card.remove(card.picks[0].id)
        XCTAssertEqual(card.picks.map(\.filename), ["b.txt"])
    }

    func testAddMovesPicksToTheChatAndShrinksHome() async throws {
        let home = RickHome(root: root.appendingPathComponent("home"))
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let card = openCard()
        await card.take([try file("a.txt", Data("a".utf8)), try file("b.txt", Data("b".utf8))])
        card.commit(into: chat)
        XCTAssertEqual(chat.attachments.map(\.filename), ["a.txt", "b.txt"])
        XCTAssertFalse(card.isOpen)
        XCTAssertTrue(card.added)
        card.open()
        XCTAssertFalse(card.added)
    }

    func testTheCardKeepsDrawingThroughItsShrinkThenStops() async {
        let card = openCard()
        card.close()
        XCTAssertTrue(card.isMounted)
        await eventually("unmounts after the shrink") { !card.isMounted }
    }

    func testReopeningDuringTheShrinkKeepsTheCardDrawn() async {
        let card = openCard()
        card.close()
        card.open()
        try? await Task.sleep(for: AttachCard.settleTime + .milliseconds(100))
        XCTAssertTrue(card.isMounted)
        XCTAssertTrue(card.isOpen)
    }

    // MARK: - Sheet height and close zone

    func testSheetHeightIsCappedByItsPreferredMaximumAndBySpaceLeft() {
        let row = NotchMetrics.trayHeight
        XCTAssertEqual(AttachCardView.maxHeight(room: 5000, rowHeight: row, bubbleBelow: false), NotchMetrics.attachSheetMaxHeight)
        XCTAssertEqual(AttachCardView.maxHeight(room: row - NotchMetrics.composerButton + 120, rowHeight: row, bubbleBelow: false), 120)
        XCTAssertEqual(AttachCardView.maxHeight(room: row - NotchMetrics.composerButton + 120 + AttachCardView.bubbleHeight + RickLiquid.apartGap,
                                                rowHeight: row, bubbleBelow: true), 120)
        XCTAssertEqual(AttachCardView.maxHeight(room: 10, rowHeight: row, bubbleBelow: true), 0)
    }

    func testTallestHomeStillLeavesTheSheetInsideTheVisibleScreen() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        vm.homeBodyHeight = 100_000
        let composerTop = vm.currentOpenContentSize.height + NotchMetrics.trayGap
        for bubbleBelow in [false, true] {
            let room = vm.attachRoom(composerTop: composerTop, composerWidth: PillFit.maxWidth(layoutWidth: 544)).below
            let height = AttachCardView.maxHeight(room: room, rowHeight: NotchMetrics.trayHeight, bubbleBelow: bubbleBelow)
            let bottom = composerTop + NotchMetrics.trayHeight - NotchMetrics.composerButton + height
                + (bubbleBelow ? AttachCardView.bubbleHeight + RickLiquid.apartGap : 0)
            XCTAssertLessThanOrEqual(bottom, screen.frame.maxY - screen.visibleFrame.minY)
            if height > 0 { XCTAssertLessThanOrEqual(bottom, vm.windowSize.height - NotchMetrics.shadowPadding) }
        }
        XCTAssertLessThanOrEqual(vm.windowSize.height, max(vm.panelMaxHeight + NotchMetrics.trayGap + vm.trayHeight + NotchMetrics.shadowPadding,
                                                           screen.frame.maxY - screen.visibleFrame.minY))
    }

    func testCloseZoneTakesInTheSheetOnlyWhileTheCardIsMounted() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let vm = NotchViewModel(screen: screen)
        let canvas = vm.windowSize
        let corner = CGPoint(x: screen.frame.midX + canvas.width / 2 - NotchMetrics.shadowPadding - 1,
                             y: screen.frame.maxY - canvas.height + NotchMetrics.shadowPadding + 1)
        XCTAssertFalse(vm.trayRect(open: true).contains(corner))
        vm.attachCard.open()
        XCTAssertTrue(vm.trayRect(open: true).contains(corner))
        XCTAssertTrue(vm.trayRect(open: true).contains(CGPoint(x: screen.frame.midX, y: vm.visibleRect(open: true).minY - NotchMetrics.trayGap - 1)))
        vm.attachCard.close()
        XCTAssertTrue(vm.trayRect(open: true).contains(corner), "stays through the shrink")
    }
}

final class AttachmentLoaderTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-loader-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func pdf(_ name: String, pages: [String]) throws -> URL {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: data)), mediaBox: &box, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        for text in pages {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])), context)
            context.endPDFPage()
        }
        context.closePDF()
        return try file(name, data as Data)
    }

    private func docx(_ name: String, text: String) throws -> URL {
        let staging = root.appendingPathComponent("stage-\(UUID().uuidString)/word")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data(#"<w:document xmlns:w="w"><w:body><w:p><w:r><w:t>\#(text)</w:t></w:r></w:p></w:body></w:document>"#.utf8).write(to: staging.appendingPathComponent("document.xml"))
        let target = root.appendingPathComponent(name)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-X", "-r", target.path, "."]
        zip.currentDirectoryURL = staging.deletingLastPathComponent()
        try zip.run()
        zip.waitUntilExit()
        return target
    }

    /// The helper process only exists inside the app bundle, so tests read PDFs in this process.
    private let inProcess: (URL, Int) async throws -> ExtractedText = { try await ContentExtractor.extract($0, limit: $1, inProcess: true) }
    private let local: (URL) async -> Bool = { _ in true }

    private func attached(_ url: URL, characters: Int = 5_000) async throws -> Attachment {
        let attachment = await load(url, characters: characters)
        return try XCTUnwrap(attachment)
    }

    private func load(_ url: URL, characters: Int = 5_000) async -> Attachment? {
        await AttachmentLoader.load(url: url, characters: characters, materialize: local, extract: inProcess)
    }

    func testPDFAndWordFilesBecomeTextAttachments() async throws {
        let report = try await attached(try pdf("report.pdf", pages: ["Alpha page about turbines", "Beta page about glaciers"]))
        XCTAssertEqual(report.filename, "report.pdf")
        XCTAssertTrue(report.text?.contains("turbines") == true && report.text?.contains("glaciers") == true)
        XCTAssertNil(report.image)
        let memo = try await attached(try docx("memo.docx", text: "Quarterly memo body"))
        XCTAssertEqual(memo.text, "Quarterly memo body")
    }

    func testALongFileIsCutWithAMarkerThatSaysHowMuchWasKept() async throws {
        let long = String(repeating: "word ", count: 60)
        let text = try await attached(try file("long.txt", Data(long.utf8)), characters: 100).text
        XCTAssertEqual(text, String(long.prefix(100)) + "\n\n[truncated: first 100 of 300 characters]")
    }

    func testAFileTheExtractorCutHasNoTotalToQuote() async throws {
        let cut = ExtractedText(text: "abcdef", truncated: true)
        let attachment = await AttachmentLoader.load(url: try file("big.pdf", Data("x".utf8)), characters: 4, materialize: local, extract: { _, _ in cut })
        XCTAssertEqual(attachment?.text, "abcd\n\n[truncated: first 4 characters]")
        XCTAssertEqual(ContentExtractor.fit(ExtractedText(text: "abc", truncated: true), characters: 100), "abc\n\n[truncated: first 3 characters]")
        XCTAssertEqual(ContentExtractor.fit(ExtractedText(text: "abc"), characters: 3), "abc")
    }

    func testTheCharacterCapAsksTheExtractorForNoMoreThanItCanUse() async throws {
        let asked = Mutex<Int?>(nil)
        _ = await AttachmentLoader.load(url: try file("a.pdf", Data("x".utf8)), characters: 250, materialize: local, extract: { _, limit in
            asked.withLock { $0 = limit }
            return ExtractedText(text: "x")
        })
        XCTAssertEqual(asked.withLock { $0 }, 1_000)
    }

    func testBinaryAndUnreadableFilesStayPathChips() async throws {
        let blank = try pdf("scan.pdf", pages: [""])
        for url in [try file("blob.dat", Data([0xFF, 0xFE, 0x00, 0x01])), try file("zeros.txt", Data(count: 300_000)), try file(".env", Data("KEY=secret".utf8)),
                    try file("id_rsa", Data("-----BEGIN-----".utf8)),
                    try file(".npmrc", Data("x".utf8)), try file("notes.txt", Data("key AKIAABCDEFGHIJKLMNOP".utf8)), try file("KEYS", Data("-----BEGIN PRIVATE KEY-----".utf8)),
                    try file("broken.docx", Data("not a zip".utf8)), blank, root!] {
            let attachment = await load(url)
            XCTAssertNil(attachment, url.lastPathComponent)
        }
    }

    func testAFileWithNoKnownExtensionIsReadAsTextWhenItIsText() async throws {
        let make = try await attached(try file("Makefile", Data("all:\n\techo hi\n".utf8)))
        XCTAssertEqual(make.text, "all:\n\techo hi\n")
        let cut = try await attached(try file("NOTES", Data(String(repeating: "é", count: 50).utf8)), characters: 10)
        XCTAssertEqual(cut.text, String(repeating: "é", count: 10) + "\n\n[truncated: first 10 characters]", "the read stopped at the byte budget, so the total is unknown")
    }

    func testAPlaceholderIsMaterializedFirstAndAFailedDownloadReadsNothing() async throws {
        let url = try file("cloud.pdf", Data("x".utf8))
        let log = Mutex<[String]>([])
        let attachment = await AttachmentLoader.load(url: url, materialize: { _ in log.withLock { $0.append("materialize") }; return false },
                                                     extract: { _, _ in log.withLock { $0.append("extract") }; return ExtractedText(text: "x") })
        XCTAssertNil(attachment)
        XCTAssertEqual(log.withLock { $0 }, ["materialize"])
        let loaded = await AttachmentLoader.load(url: url, materialize: { _ in log.withLock { $0.append("materialize") }; return true },
                                                 extract: { _, _ in log.withLock { $0.append("extract") }; return ExtractedText(text: "x") })
        XCTAssertEqual(loaded?.text, "x")
        XCTAssertEqual(log.withLock { $0 }, ["materialize", "materialize", "extract"])
    }

    func testMaterializingWaitsForTheDownloadAndGivesUpAtTheTimeout() async {
        let url = URL(fileURLWithPath: "/x")
        let local = Mutex(false), started = Mutex(0), stopped = Mutex(0)
        let arrived = await AttachmentLoader.materialized(url, timeout: .seconds(5), dataless: { _ in !local.withLock { $0 } },
                                                          download: { _ in started.withLock { $0 += 1 }; Task { try? await Task.sleep(for: .milliseconds(300)); local.withLock { $0 = true } }; return { stopped.withLock { $0 += 1 } } })
        XCTAssertTrue(arrived)
        XCTAssertEqual(stopped.withLock { $0 }, 0, "a download that arrived is not cancelled")
        XCTAssertEqual(started.withLock { $0 }, 1)
        let stuck = await AttachmentLoader.materialized(url, timeout: .milliseconds(400), dataless: { _ in true }, download: { _ in { stopped.withLock { $0 += 1 } } })
        XCTAssertFalse(stuck)
        XCTAssertEqual(stopped.withLock { $0 }, 1, "a download that timed out is cancelled")
        let already = await AttachmentLoader.materialized(url, dataless: { _ in false }, download: { _ in XCTFail("a local file is not downloaded"); return {} })
        XCTAssertTrue(already)
    }

    func testOnlyAPlaceholderGetsTheICloudNotice() throws {
        XCTAssertNil(AttachmentLoader.cloudNotice(for: try file("here.txt", Data("x".utf8))))
        XCTAssertNil(AttachmentLoader.cloudNotice(for: root.appendingPathComponent("missing")))
    }

    func testARealFileIsNotAPlaceholder() throws {
        XCTAssertFalse(AttachmentLoader.isDataless(try file("here.txt", Data("x".utf8))))
        XCTAssertFalse(AttachmentLoader.isDataless(root.appendingPathComponent("missing")))
    }
}

final class DropIntakeTests: XCTestCase {
    private let folder = DropIntake.FileInfo(isFolder: true, bytes: 0)
    private func info(bytes: Int = 10) -> DropIntake.FileInfo { .init(isFolder: false, bytes: bytes) }
    private func screen(_ items: [DropIntake.Item], room: Int = DropIntake.maxAttachments, _ inspect: @escaping (URL) -> DropIntake.FileInfo? = { _ in DropIntake.FileInfo(isFolder: false, bytes: 10) }) -> (accepted: [DropIntake.Item], notes: [String]) {
        DropIntake.screen(items, room: room, inspect: inspect)
    }

    func testFilesImagesAndTextAreAllAcceptedInOrder() {
        let items: [DropIntake.Item] = [.file(URL(fileURLWithPath: "/a.txt")), .image(Data([1])), .text("hello")]
        let result = screen(items)
        XCTAssertEqual(result.accepted, items)
        XCTAssertTrue(result.notes.isEmpty)
    }

    func testDroppedTextPastTheFileLimitIsRefused() {
        let result = screen([.text(String(repeating: "a", count: DropIntake.maxFileBytes + 1)), .text("ok")])
        XCTAssertEqual(result.accepted, [.text("ok")])
        XCTAssertEqual(result.notes.count, 1)
    }

    func testAFolderIsRefusedWithAReasonAndTheRestStillGoThrough() {
        let dir = URL(fileURLWithPath: "/Users/me/Projects"), file = URL(fileURLWithPath: "/Users/me/a.txt")
        let result = screen([.file(dir), .file(file)]) { $0 == dir ? self.folder : self.info() }
        XCTAssertEqual(result.accepted, [.file(file)])
        XCTAssertEqual(result.notes.count, 1)
        XCTAssertTrue(result.notes[0].contains("Projects") && result.notes[0].contains("folder"))
    }

    func testHugeFilesAndHugeImagesAreRefusedByName() {
        let big = URL(fileURLWithPath: "/disk.dmg"), photo = URL(fileURLWithPath: "/raw.png"), ok = URL(fileURLWithPath: "/notes.md")
        let result = screen([.file(big), .file(photo), .file(ok), .image(Data(count: AttachmentLoader.maxImageBytes + 1))]) {
            switch $0 {
            case big: self.info(bytes: DropIntake.maxFileBytes + 1)
            case photo: self.info(bytes: AttachmentLoader.maxImageBytes + 1)
            default: self.info()
            }
        }
        XCTAssertEqual(result.accepted, [.file(ok)])
        XCTAssertEqual(result.notes.count, 3)
        XCTAssertTrue(result.notes[0].contains("disk.dmg") && result.notes[1].contains("raw.png"))
    }

    func testOnlyTheRoomLeftInTheDraftIsTakenAndTheRestAreCounted() {
        let items = (0..<25).map { DropIntake.Item.file(URL(fileURLWithPath: "/f\($0).txt")) }
        let result = screen(items, room: 3)
        XCTAssertEqual(result.accepted, Array(items.prefix(3)))
        XCTAssertEqual(result.notes.count, 1)
        XCTAssertTrue(result.notes[0].contains("22"))
        XCTAssertTrue(screen(items, room: 0).accepted.isEmpty)
        XCTAssertTrue(screen(items, room: -4).accepted.isEmpty, "a draft already over the cap takes nothing")
    }

    func testAWebLinkAnUnreadableFileAndEmptyTextAreHandled() {
        let link = URL(string: "https://example.com/pic.png")!
        let result = screen([.file(link), .file(URL(fileURLWithPath: "/gone.txt")), .text("")]) { _ in nil }
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertEqual(result.notes.count, 2)
        XCTAssertTrue(screen([]).accepted.isEmpty)
    }

    func testDroppedTextBecomesAnAttachmentCutToTheLimit() async throws {
        let long = String(repeating: "word ", count: 500)
        let loaded = await DropIntake.load(.text(long), characters: 100)
        let attachment = try XCTUnwrap(loaded)
        XCTAssertTrue(attachment.text?.contains("[truncated") == true)
        let blank = await DropIntake.load(.text("  \n"), characters: 100)
        XCTAssertNil(blank)
    }
}
