@testable import Rick
import XCTest

final class CommandLineToolTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-cli-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func helper() throws -> URL {
        let url = root.appendingPathComponent("rick-helper")
        try "#!/bin/sh\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    func testInstallLinksIntoANewFolderAndReplacesAnEarlierLink() throws {
        let folder = root.appendingPathComponent("bin")
        let link = try CommandLineTool.install(helper: try helper(), into: folder)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), root.appendingPathComponent("rick-helper").path)
        XCTAssertNoThrow(try CommandLineTool.install(helper: try helper(), into: folder))
    }

    func testARealFileNamedRickIsNeverOverwritten() throws {
        let folder = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "mine".write(to: folder.appendingPathComponent("rick"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CommandLineTool.install(helper: try helper(), into: folder))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("rick"), encoding: .utf8), "mine")
    }

    func testAMissingHelperIsRefusedWithAReason() {
        XCTAssertThrowsError(try CommandLineTool.install(helper: root.appendingPathComponent("absent"), into: root))
    }
}
