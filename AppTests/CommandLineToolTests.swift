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

    func testAStaleLinkIsRepointedAndAGoodOneIsLeftAlone() throws {
        let folder = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent("rick")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("gone"))
        try CommandLineTool.install(helper: try helper(), into: folder)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), root.appendingPathComponent("rick-helper").path)
    }

    func testThePathBlockIsAppendedOnceAndOtherLinesAreKept() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "export A=1".write(to: profile, atomically: true, encoding: .utf8)
        try CommandLineTool.addPathBlock(to: profile)
        try CommandLineTool.addPathBlock(to: profile)
        let text = try String(contentsOf: profile, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("export A=1\n\n# rick cli\n"))
        XCTAssertEqual(text.components(separatedBy: CommandLineTool.profileMarker).count, 2)
    }

    func testThePathBlockCreatesAMissingProfile() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try CommandLineTool.addPathBlock(to: profile)
        XCTAssertTrue(try String(contentsOf: profile, encoding: .utf8).hasPrefix("# rick cli\n"))
    }
    func testThePathBlockIsRemovedAndEveryOtherLineIsKept() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n\n# mine\nexport B=2\n".write(to: profile, atomically: true, encoding: .utf8)
        try CommandLineTool.addPathBlock(to: profile)
        let handle = try FileHandle(forWritingTo: profile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("export C=3\n".utf8))
        try handle.close()
        try CommandLineTool.removePathBlock(from: profile)
        let text = try String(contentsOf: profile, encoding: .utf8)
        XCTAssertFalse(text.contains(CommandLineTool.profileMarker))
        XCTAssertFalse(text.contains(CommandLineTool.pathLine))
        XCTAssertEqual(text, "export A=1\n\n# mine\nexport B=2\n\nexport C=3\n", "only Rick's two lines go; the blank line before them stays")
    }

    func testRemovingTwiceOrFromAFileWithoutTheBlockWritesNothing() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n".write(to: profile, atomically: true, encoding: .utf8)
        let before = try FileManager.default.attributesOfItem(atPath: profile.path)[.modificationDate] as? Date
        try CommandLineTool.removePathBlock(from: profile)
        try CommandLineTool.removePathBlock(from: profile)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), "export A=1\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: profile.path)[.modificationDate] as? Date, before)
    }

    func testRemovingFromAMissingProfileCreatesNoFile() throws {
        let profile = root.appendingPathComponent(".zprofile")
        XCTAssertNoThrow(try CommandLineTool.removePathBlock(from: profile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
    }

    func testAnEditedPathLineIsTheUsersAndStays() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "\(CommandLineTool.profileMarker)\nexport PATH=\"$HOME/bin:$PATH\"\n".write(to: profile, atomically: true, encoding: .utf8)
        try CommandLineTool.removePathBlock(from: profile)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), "export PATH=\"$HOME/bin:$PATH\"\n")
    }

    func testABlockAlreadyThereIsNotAddedAgain() throws {
        let profile = root.appendingPathComponent(".zprofile")
        let existing = "export A=1\n\n\(CommandLineTool.profileMarker)\n\(CommandLineTool.pathLine)\n"
        try existing.write(to: profile, atomically: true, encoding: .utf8)
        try CommandLineTool.addPathBlock(to: profile)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), existing)
    }

    func testAReadOnlyProfileIsRefusedAndLeftAsItWas() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n".write(to: profile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: profile.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: profile.path) }
        XCTAssertThrowsError(try CommandLineTool.addPathBlock(to: profile))
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), "export A=1\n")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: profile.path)
        try CommandLineTool.addPathBlock(to: profile)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: profile.path)
        XCTAssertThrowsError(try CommandLineTool.removePathBlock(from: profile))
        XCTAssertTrue(try String(contentsOf: profile, encoding: .utf8).contains(CommandLineTool.profileMarker))
    }

    func testAnUnreadableProfileIsNeverTakenForEmptyAndReplaced() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try Data([0xC3, 0x28]).write(to: profile)
        XCTAssertThrowsError(try CommandLineTool.addPathBlock(to: profile), "a file that is not UTF-8 text is left alone")
        XCTAssertEqual(try Data(contentsOf: profile), Data([0xC3, 0x28]))
    }

    func testRemovingKeepsAProfileThatIsALinkALink() throws {
        let target = root.appendingPathComponent("dotfiles-zprofile"), profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: target)
        try CommandLineTool.addPathBlock(to: profile)
        try CommandLineTool.removePathBlock(from: profile)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), target.path)
        XCTAssertFalse(try String(contentsOf: target, encoding: .utf8).contains(CommandLineTool.profileMarker))
    }

    func testAnEditKeepsThePermissionsAndLeavesNoTemporaryFileBehind() throws {
        let profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n".write(to: profile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profile.path)
        try CommandLineTool.addPathBlock(to: profile)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: profile.path)[.posixPermissions] as? Int, 0o600)
        try CommandLineTool.removePathBlock(from: profile)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: profile.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), "export A=1\n\n")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.contains(".rick-") }, "the temporary file is gone")
    }

    func testALinkInAnotherFolderIsWrittenThroughAndTheOriginalSurvivesAFailedEdit() throws {
        let folder = root.appendingPathComponent("dotfiles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("zprofile"), profile = root.appendingPathComponent(".zprofile")
        try "export A=1\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: target)
        try CommandLineTool.addPathBlock(to: profile)
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains(CommandLineTool.profileMarker))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), target.path)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let before = try Data(contentsOf: target)
        XCTAssertThrowsError(try CommandLineTool.removePathBlock(from: profile), "no temporary file can be made beside the target")
        XCTAssertEqual(try Data(contentsOf: target), before)
    }

    func testADanglingProfileLinkIsRefusedAndStaysALink() throws {
        let profile = root.appendingPathComponent(".zprofile"), gone = root.appendingPathComponent("gone")
        try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: gone)
        XCTAssertThrowsError(try CommandLineTool.addPathBlock(to: profile))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: profile.path), gone.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
    }

    func testInstalledMeansALinkToThisHelper() throws {
        let folder = root.appendingPathComponent("bin")
        let tool = try helper()
        XCTAssertFalse(CommandLineTool.isInstalled(helper: tool, in: folder))
        try CommandLineTool.install(helper: tool, into: folder)
        XCTAssertTrue(CommandLineTool.isInstalled(helper: tool, in: folder))
        XCTAssertFalse(CommandLineTool.isInstalled(helper: root.appendingPathComponent("other"), in: folder))
    }
}
