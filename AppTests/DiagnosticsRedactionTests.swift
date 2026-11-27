@testable import Rick
import Foundation
import RHome
import XCTest

final class DiagnosticsRedactionTests: XCTestCase {
    private let home = NSHomeDirectory()
    private lazy var rickHome = RickHome(root: URL(fileURLWithPath: home + "/.rick", isDirectory: true))

    private func redact(_ text: String) -> String { Diagnostics.redact(text, home: rickHome) }

    func testAFileInTheHomeFolderLosesItsFoldersAndItsName() {
        XCTAssertEqual(redact("Opened \(home)/Documents/Taxes-divorce.pdf today"), "Opened ~/…/<name> today")
        XCTAssertEqual(redact("file://\(home)/Desktop/a.png"), "~/…/<name>")
        XCTAssertEqual(redact("in \(home) now"), "in ~ now")
    }

    func testAQuotedPathWithSpacesGoesWhole() {
        XCTAssertEqual(redact("\"path\" : \"\(home)/Documents/My Taxes 2025.pdf\""), "\"path\" : \"~/…/<name>\"")
    }

    func testRicksOwnFilesKeepTheirNamesButNotTheirFolders() {
        XCTAssertEqual(redact("Wrote \(home)/.rick/logs/rick.log"), "Wrote ~/…/rick.log")
        XCTAssertEqual(redact("Wrote \(home)/.rick/settings.json"), "Wrote ~/…/settings.json")
        XCTAssertEqual(redact("Wrote \(home)/.rickety/x.txt"), "Wrote ~/…/<name>")
    }

    func testAnUnrelatedPathOutsideTheHomeFolderSurvives() {
        XCTAssertEqual(redact("/Applications/Rick.app/Contents/MacOS/Rick"), "/Applications/Rick.app/Contents/MacOS/Rick")
    }

    func testAWebAddressKeepsItsSiteAndPathAndLosesCredentialsQueryAndFragment() {
        XCTAssertEqual(redact("https://user:pass@example.com/path/x"), "https://example.com/path/x")
        XCTAssertEqual(redact("https://example.com/a?token=abc&x=1#frag"), "https://example.com/a")
        XCTAssertEqual(redact("https://u:p@example.com/a?x=1"), "https://example.com/a")
        XCTAssertEqual(redact("see https://example.com/docs/page now"), "see https://example.com/docs/page now")
    }

    func testEveryKeyPrefixIsTakenOut() {
        for key in ["sk-ant-api03-abcdefghijklmnop", "sk-proj-abcdefghijklmnop", "tvly-dev-abcdefghijklmnop1234", "AIzaSyA1234567890abcdefghijkl",
                    "ghp_abcdefghijklmnopqrstuv", "xoxb-1234567890-abcdef"] {
            XCTAssertEqual(redact("using \(key) now"), "using <redacted> now", key)
        }
    }

    func testBearerTokensAndNamedSecretsAreTakenOut() {
        XCTAssertEqual(redact("sent Bearer abc.def-123 ok"), "sent Bearer <redacted> ok")
        XCTAssertFalse(redact("Authorization: Bearer abc.def-123").contains("abc.def-123"))
        XCTAssertEqual(redact("api_key=abc123 password: hunter2"), "api_key=<redacted> password: <redacted>")
    }

    func testTelegramBotTokensAndNumericIdsAreTakenOut() {
        XCTAssertEqual(redact("using 123456789:AAH-abcdefghijklmnopqrstuvwxyz_12345 now"), "using <redacted> now")
        XCTAssertEqual(redact("chat_id=123456789"), "chat_id=<redacted>")
        XCTAssertEqual(redact("owner_id: -100123456"), "owner_id: <redacted>")
        XCTAssertEqual(redact("message from 987654321"), "message from <redacted>")
    }

    func testEmailAddressesAreTakenOut() {
        XCTAssertEqual(redact("mail me at a.b+c@example.com please"), "mail me at <email> please")
    }

    func testTheAccountNameIsTakenOutOfVolumeAndHostNames() throws {
        let name = NSUserName()
        try XCTSkipIf(name.count <= 2, "Names of one or two characters are left alone.")
        XCTAssertEqual(redact("host \(name)-MacBook volume /Volumes/\(name)"), "host <user>-MacBook volume /Volumes/<user>")
    }

    func testALongUnbrokenTokenGoesAndAShorterOneStays() {
        XCTAssertEqual(redact("t " + String(repeating: "a", count: 40)), "t <redacted>")
        let short = String(repeating: "a", count: 39)
        XCTAssertEqual(redact("t " + short), "t " + short)
    }

    func testPlainCrashTextSurvivesUnchanged() throws {
        let text = "Rick 1.2 (45)\nmacOS 27.0 Model Mac15,3\nfd 1234 crashed in -[NSView layout] at 0x00007ff8a1b2c3d4\nUUID 3F2504E0-4F89-11D3-9A0C-0305E82C3301\nat 12:34:56.789"
        try XCTSkipIf(text.contains(NSUserName()), "The account name would be replaced.")
        XCTAssertEqual(redact(text), text)
    }

    func testAReportFileIsRedactedBeforeItIsShown() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-diagnostic-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try "{\"owner\": \"a@example.com\", \"path\": \"\(home)/Documents/Taxes.pdf\"}".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try Diagnostics.report(file: file, home: rickHome), "{\"owner\": \"<email>\", \"path\": \"~/…/<name>\"}")
    }
}
