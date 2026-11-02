@testable import Rick
import RLink
import XCTest

final class PhoneMentionsTests: XCTestCase {
    func testAPersonReachesThePhoneAsANameAndNothingElse() {
        let person = MentionItem(group: .people, title: "Alex Chen", detail: "alex@example.com", ref: "Alex Chen, 555 0100, alex@example.com")
        let rows = PhoneMentions.rows(for: "alex", in: [person])
        XCTAssertEqual(rows, [LinkMention(group: .people, title: "Alex Chen", insert: "my contact Alex Chen")])
        XCTAssertFalse(String(describing: rows).contains("555"))
        XCTAssertFalse(String(describing: rows).contains("example.com"))
    }

    func testEachNewGroupTypesANameTheModelCanFindAgain() {
        let items = [
            MentionItem(group: .attachments, title: "Budget Q2.xlsx", detail: "Attached Tuesday", ref: "a1"),
            MentionItem(group: .photos, title: "IMG_0042.HEIC", detail: "Oct 12, 2026", ref: "photo:1"),
            MentionItem(group: .photos, title: "Budget trip", detail: "Album, 12 photos", ref: "album:2"),
            MentionItem(group: .windows, title: "Numbers: Ledger", detail: "Open now", ref: "7"),
        ]
        let inserts = Dictionary(PhoneMentions.rows(for: "", in: items).map { ($0.title, $0.insert) }) { $1 }
        XCTAssertEqual(inserts["Budget Q2.xlsx"], "the attachment Budget Q2.xlsx")
        XCTAssertEqual(inserts["IMG_0042.HEIC"], "the photo IMG_0042.HEIC")
        XCTAssertEqual(inserts["Budget trip"], "the photo album Budget trip")
        XCTAssertEqual(inserts["Numbers: Ledger"], "the window Numbers: Ledger")
    }

    func testAGroupRickHasNoPermissionForIsAbsentNotARowThatAsks() {
        let asking = MentionItem(group: .people, title: "Allow Rick to look in Contacts", detail: "", access: .needsAccess)
        let denied = MentionItem(group: .windows, title: "Screen Recording is off for Rick. Open Settings to turn it on.", detail: "", access: .denied)
        XCTAssertEqual(PhoneMentions.rows(for: "", in: [asking, denied]), [])
    }

    func testFilesSkillsAndAppsKeepTheirTextAndEveryGroupHasAChipLabel() {
        let rows = PhoneMentions.rows(for: "", in: [MentionItem(group: .skills, title: "Summarize", detail: "A short summary"), MentionItem(group: .apps, title: "Numbers", detail: "/Applications/Numbers.app")])
        XCTAssertEqual(rows.map(\.insert), ["$Summarize", "Use the Numbers app"])
        XCTAssertEqual(Set(LinkMention.Group.allCases.map(\.rawValue)), Set(MentionItem.Group.allCases.map { $0.rawValue.lowercased() }))
    }
}
