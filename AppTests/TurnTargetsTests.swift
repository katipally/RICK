@testable import Rick
import RChat
import RStore
import XCTest

final class TurnTargetsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("turn-targets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func makeFile(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url.standardizedFileURL
    }

    func testEmptyInputFindsNothing() {
        XCTAssertTrue(TurnTargets.find(in: []).isEmpty)
        XCTAssertTrue(TurnTargets.find(in: ["", "no targets here"]).isEmpty)
    }

    func testHTTPLinkIsFoundWithItsHost() {
        let found = TurnTargets.find(in: ["See https://example.com/docs, then continue."])
        XCTAssertEqual(found.map(\.kind), [.link])
        XCTAssertEqual(found.first?.url.absoluteString, "https://example.com/docs")
        XCTAssertEqual(found.first?.name, "example.com")
    }

    func testBareFileNamesAreNotLinks() {
        XCTAssertTrue(TurnTargets.find(in: ["Edit main.py and Calculator.app"]).isEmpty)
    }

    func testHomePathToExistingFileIsFound() throws {
        let name = "rick-turn-targets-\(UUID().uuidString).txt"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let found = TurnTargets.find(in: ["Saved to ~/\(name)."])
        XCTAssertEqual(found.map(\.kind), [.file])
        XCTAssertEqual(found.first?.url.lastPathComponent, name)
        XCTAssertEqual(found.first?.name, name)
    }

    func testAbsolutePathInToolArgumentIsFound() throws {
        let file = try makeFile("notes.md")
        let found = TurnTargets.find(in: ["path=\(file.path)"])
        XCTAssertEqual(found.map(\.url), [file])
    }

    func testMissingPathIsIgnored() {
        XCTAssertTrue(TurnTargets.find(in: ["Open /definitely/not/here/\(UUID().uuidString).txt or ~/nope-\(UUID().uuidString)"]).isEmpty)
    }

    func testAppBundleIsAnAppNamedWithoutExtension() throws {
        let app = "/System/Applications/Calculator.app"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: app))
        let found = TurnTargets.find(in: ["Launch \(app) now"])
        XCTAssertEqual(found.map(\.kind), [.app])
        XCTAssertEqual(found.first?.name, "Calculator")
    }

    func testFileURLCountsAsAPath() throws {
        let file = try makeFile("a.txt")
        XCTAssertEqual(TurnTargets.find(in: [file.absoluteString]).map(\.url), [file])
    }

    func testDuplicatesAcrossStringsAreDropped() throws {
        let file = try makeFile("dup.txt")
        let found = TurnTargets.find(in: ["\(file.path) and \(file.path)", "again \(file.path)", "https://a.com https://a.com"])
        XCTAssertEqual(found.filter { $0.kind == .file }.count, 1)
        XCTAssertEqual(found.filter { $0.kind == .link }.count, 1)
    }

    func testEachKindIsCapped() throws {
        let files = try (0..<5).map { try makeFile("f\($0).txt").path }
        let links = (0..<5).map { "https://host\($0).com" }
        let found = TurnTargets.find(in: files + links)
        XCTAssertEqual(found.filter { $0.kind == .file }.count, TurnTargets.limit)
        XCTAssertEqual(found.filter { $0.kind == .link }.count, TurnTargets.limit)
    }

    func testStepsAreDetailsAndRunningStepsBelongToThePill() {
        let parts: [ReplyPart] = [.text("a"), .tool(ToolStep(name: "t", status: .done)), .tool(ToolStep(name: "u", status: .running)), .text("b")]
        XCTAssertEqual(TurnDetail.shownParts(parts, details: false), 2)
        XCTAssertEqual(TurnDetail.shownParts(parts, details: true), 3)
        XCTAssertEqual(TurnDetail.shownParts([], details: true), 0)
    }

    func testPicturesAreShownWithDetailsOff() {
        let picture = ImageSource(mediaType: "image/png", file: String(repeating: "a", count: 64) + ".png", name: "fox")
        let parts: [ReplyPart] = [.text("a"), .tool(ToolStep(name: "generate_image", status: .done)), .image(picture)]
        XCTAssertEqual(TurnDetail.shownParts(parts, details: false), 2)
        XCTAssertEqual(TurnDetail.shownParts(parts, details: true), 3)
    }

    func testPicturesOfATurnAreItsStoredFilesThatStillExistOnceEach() throws {
        let present = String(repeating: "a", count: 64) + ".png", gone = String(repeating: "b", count: 64) + ".png"
        try Data("x".utf8).write(to: directory.appendingPathComponent(present))
        let store = AttachmentStore(directory: directory)
        let source = { (file: String?) in ImageSource(mediaType: "image/png", file: file) }
        let parts: [ReplyPart] = [.image(source(present)), .image(source(gone)), .image(source(present)), .image(source(nil)), .text("x")]
        XCTAssertEqual(TurnPictures.files(in: parts, store: store), [directory.appendingPathComponent(present).standardizedFileURL])
        XCTAssertTrue(TurnPictures.files(in: parts, store: nil).isEmpty)
    }

    func testEndNotesAreDetailsExceptWhatTheReaderMustKnow() {
        XCTAssertTrue(TurnDetail.showsEndNote(.stopped, shown: 0, details: false), "a reply the person cut short always says so")
        XCTAssertTrue(TurnDetail.showsEndNote(.interrupted, shown: 1, details: false))
        XCTAssertFalse(TurnDetail.showsEndNote(.cutOff, shown: 1, details: false))
        XCTAssertTrue(TurnDetail.showsEndNote(.cutOff, shown: 1, details: true))
        XCTAssertTrue(TurnDetail.showsEndNote(.failed("x"), shown: 0, details: false))
        XCTAssertFalse(TurnDetail.showsEndNote(.failed("x"), shown: 1, details: false))
        XCTAssertTrue(TurnDetail.showsEndNote(.unavailable("x"), shown: 2, details: true))
        XCTAssertTrue(TurnDetail.showsEndNote(.limited, shown: 3, details: false), "a turn that ran out of budget always says so")
        XCTAssertFalse(TurnDetail.showsEndNote(.complete, shown: 0, details: true))
        XCTAssertFalse(TurnDetail.showsEndNote(nil, shown: 0, details: true))
    }
}
