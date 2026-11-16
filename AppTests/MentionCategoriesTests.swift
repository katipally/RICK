@testable import Rick
import RChat
import RStore
import RTools
import Synchronization
import XCTest

private final class Calls: Sendable {
    private let log = Mutex<[String]>([])
    func add(_ call: String) { log.withLock { $0.append(call) } }
    var all: [String] { log.withLock { $0 } }
}

private struct FakeContacts: ContactSearching {
    let found: [ContactItem]
    let calls: Calls
    func search(_ query: String, limit: Int) async throws -> [ContactItem] { calls.add("contacts:\(query):\(limit)"); return found }
}

final class MentionCategoriesTests: XCTestCase {
    private let alex = ContactItem(name: "Alex Chen", organization: "Acme", phones: ["+1 555 0100", "2", "3", "4"], emails: ["a@acme.test"])
    private let window = WindowInfo(id: 7, owner: "Safari", title: "Budget", bundleID: "com.apple.Safari")

    private func seams(_ calls: Calls = Calls(), contacts: MentionAccess = .granted, photos: MentionAccess = .granted, screen: MentionAccess = .granted) -> MentionSeams {
        var seams = MentionSeams()
        seams.contactsAccess = { contacts }
        seams.contacts = FakeContacts(found: [alex], calls: calls)
        seams.requestContacts = { calls.add("requestContacts") }
        seams.photosAccess = { photos }
        seams.requestPhotos = { calls.add("requestPhotos") }
        seams.searchPhotos = { calls.add("photos:\($0)"); return [PhotoHit(ref: "photo:1", title: "IMG_0001.HEIC", date: Date(timeIntervalSince1970: 0), count: 1), PhotoHit(ref: "album:2", title: "Budget trip", date: nil, count: 12)] }
        seams.screenAccess = { screen }
        seams.requestScreen = { calls.add("requestScreen") }
        let open = [window, WindowInfo(id: 8, owner: "Finder", title: "", bundleID: "com.apple.finder")]
        seams.windows = { open }
        return seams
    }

    private func titles(_ items: [MentionItem], _ group: MentionItem.Group) -> [String] { items.filter { $0.group == group }.map(\.title) }

    func testGroupsListInTheDesignOrder() {
        XCTAssertEqual(MentionItem.Group.allCases.map(\.rawValue), ["Files", "Skills", "Attachments", "Apps", "People", "Photos", "Windows", "Commands"])
    }

    func testPeopleAskFirstAndNothingIsReadBeforeAccess() async {
        let calls = Calls()
        let asking = await MentionCategories.items(for: "alex", seams: seams(calls, contacts: .notDetermined, photos: .denied))
        XCTAssertEqual(asking.filter { $0.group == .people }.map(\.access), [.needsAccess])
        let denied = await MentionCategories.items(for: "alex", seams: seams(calls, contacts: .denied, photos: .denied))
        XCTAssertEqual(denied.filter { $0.group == .people }.map(\.access), [.denied])
        XCTAssertTrue(denied.first { $0.group == .people }?.title.contains("off") == true)
        XCTAssertEqual(calls.all, [], "no contact is read and no prompt shown while access is missing")
    }

    func testPeopleNeedAQueryAndCarryACardTheModelCanUse() async {
        let calls = Calls()
        let bare = await MentionCategories.items(for: "", seams: seams(calls, photos: .denied))
        XCTAssertEqual(titles(bare, .people), [])
        XCTAssertEqual(calls.all, [])
        let found = await MentionCategories.items(for: "alex", seams: seams(calls, photos: .denied))
        let person = try? XCTUnwrap(found.first { $0.group == .people })
        XCTAssertEqual(person?.title, "Alex Chen")
        XCTAssertEqual(person?.detail, "Acme")
        XCTAssertEqual(person?.ref, "Alex Chen, Acme, +1 555 0100, 2, 3, a@acme.test", "three phones at most")
        XCTAssertEqual(calls.all, ["contacts:alex:\(MentionCategories.contactLimit)"])
    }

    func testPhotosAskFirstThenListFilesAndAlbums() async {
        let calls = Calls()
        let asking = await MentionCategories.items(for: "bud", seams: seams(calls, contacts: .denied, photos: .notDetermined))
        XCTAssertEqual(asking.filter { $0.group == .photos }.map(\.access), [.needsAccess])
        XCTAssertEqual(calls.all, [])
        let found = await MentionCategories.items(for: "bud", seams: seams(calls, contacts: .denied))
        XCTAssertEqual(found.filter { $0.group == .photos }.map(\.detail), [Date(timeIntervalSince1970: 0).formatted(date: .abbreviated, time: .omitted), "Album, 12 photos"])
        XCTAssertEqual(calls.all, ["photos:bud"])
        let bare = await MentionCategories.items(for: "", seams: seams(calls, contacts: .denied))
        XCTAssertEqual(titles(bare, .photos), [], "a bare @ never scans the library")
    }

    func testWindowsNeedScreenRecordingAndShowOwnerAndTitle() async {
        for access in [MentionAccess.notDetermined, .denied] {
            let items = await MentionCategories.items(for: "", seams: seams(screen: access))
            XCTAssertEqual(items.filter { $0.group == .windows }.map(\.access), [access == .denied ? .denied : .needsAccess])
        }
        let listed = await MentionCategories.items(for: "", seams: seams())
        XCTAssertEqual(titles(listed, .windows), ["Safari: Budget", "Finder"])
        XCTAssertEqual(listed.filter { $0.group == .windows }.map(\.ref), ["7", "8"])
    }

    func testRecentAttachmentsNameImagesByDate() async {
        var seams = MentionSeams()
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        seams.recentAttachments = { [SavedAttachment.fixture("m#0", name: nil, date: when), SavedAttachment.fixture("m#1", name: "notes.md", date: when)] }
        let items = await MentionCategories.items(for: "", seams: seams)
        XCTAssertEqual(titles(items, .attachments), ["Image from \(when.formatted(date: .abbreviated, time: .shortened))", "notes.md"])
        XCTAssertEqual(items.filter { $0.group == .attachments }.map(\.ref), ["m#0", "m#1"])
    }

    func testANoticeShowsForABareAtOrTheGroupNameAndLeadsItsGroup() {
        let notice = MentionItem(group: .people, title: "Contacts is off", detail: "", access: .denied)
        let person = MentionItem(group: .people, title: "Alex", detail: "")
        func rows(_ query: String) -> [String] { MentionMatcher.rows(for: query, in: [person, notice]).map(\.item.title) }
        XCTAssertEqual(rows(""), ["Contacts is off", "Alex"])
        XCTAssertEqual(rows("peo"), ["Contacts is off"])
        XCTAssertEqual(rows("PEOPLE"), ["Contacts is off"])
        XCTAssertEqual(rows("al"), ["Alex"], "a name query does not show the notice")
        XCTAssertEqual(rows("zzz"), [])
    }

    func testManyRowsAreCappedPerGroupAndZeroResultsAreEmpty() {
        let windows = (0..<50).map { MentionItem(group: .windows, title: "Window \($0)", detail: "", ref: "\($0)") }
        XCTAssertEqual(MentionMatcher.rows(for: "window", in: windows).count, MentionMatcher.perGroup)
        XCTAssertTrue(MentionMatcher.rows(for: "nothing", in: windows).isEmpty)
        XCTAssertTrue(MentionMatcher.rows(for: "", in: []).isEmpty)
    }

    func testRowsOfOneNameButDifferentSubjectsStayApart() {
        let a = MentionItem(group: .windows, title: "Safari", detail: "Open now", ref: "1")
        let b = MentionItem(group: .windows, title: "Safari", detail: "Open now", ref: "2")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(MentionMatcher.rows(for: "saf", in: [a, b]).count, 2)
        XCTAssertEqual(MentionItem(group: .files, title: "a", detail: "/a").id, "Files/a//a")
    }

    func testAskingAndSettingsTargetTheRightPermission() async {
        let calls = Calls()
        let seams = seams(calls)
        for group in [MentionItem.Group.people, .photos, .windows, .files] { await MentionCategories.requestAccess(for: group, seams: seams) }
        XCTAssertEqual(calls.all, ["requestContacts", "requestPhotos", "requestScreen"])
        XCTAssertTrue(MentionCategories.settingsURL(for: .people)?.absoluteString.hasSuffix("Privacy_Contacts") == true)
        XCTAssertTrue(MentionCategories.settingsURL(for: .photos)?.absoluteString.hasSuffix("Privacy_Photos") == true)
        XCTAssertTrue(MentionCategories.settingsURL(for: .windows)?.absoluteString.hasSuffix("Privacy_ScreenCapture") == true)
        XCTAssertNil(MentionCategories.settingsURL(for: .apps))
    }

    func testTheTextBudgetIsAQuarterOfTheWindow() {
        XCTAssertEqual(MentionCategories.characters(contextTokens: nil), 7_168)
        XCTAssertEqual(MentionCategories.characters(contextTokens: 16_384), 14_336)
        XCTAssertEqual(MentionCategories.cap("abcdef", to: 3), "abc\n[Cut to fit the model's context.]")
        XCTAssertEqual(MentionCategories.cap("abc", to: 3), "abc")
    }

    func testASavedTextFileComesBackAsAnAttachmentWithinTheBudget() async {
        var seams = MentionSeams()
        seams.savedContent = { _ in .text(name: "notes.md", text: String(repeating: "x", count: 50_000)) }
        let item = MentionItem(group: .attachments, title: "notes.md", detail: "", ref: "m#1")
        let payload = await MentionCategories.payload(for: item, seams: seams, vision: false, characters: MentionCategories.characters(contextTokens: nil))
        XCTAssertEqual(payload.attachments.map(\.filename), ["notes.md"])
        XCTAssertLessThan(payload.attachments[0].text?.count ?? .max, 7_300)
        XCTAssertEqual(payload.text, "")
    }

    func testASavedImageNeedsVisionAndAGoneOneSaysSo() async {
        var seams = MentionSeams()
        seams.savedContent = { _ in .image(ImageSource(mediaType: "image/jpeg", base64Data: "aGk=")) }
        let item = MentionItem(group: .attachments, title: "Image from today", detail: "", ref: "m#0")
        let seen = await MentionCategories.payload(for: item, seams: seams, vision: true, characters: 100)
        XCTAssertEqual(seen.attachments.first?.image?.base64Data, "aGk=")
        let blind = await MentionCategories.payload(for: item, seams: seams, vision: false, characters: 100)
        XCTAssertTrue(blind.attachments.isEmpty)
        XCTAssertTrue(blind.text.contains("cannot see"))
        seams.savedContent = { _ in nil }
        let gone = await MentionCategories.payload(for: item, seams: seams, vision: true, characters: 100)
        XCTAssertEqual(gone.text, "[Image from today is no longer saved]")
    }

    func testAPersonBecomesOneCappedLineOfText() async {
        let item = MentionItem(group: .people, title: "Alex", detail: "", ref: String(repeating: "N", count: 20_000))
        let payload = await MentionCategories.payload(for: item, seams: MentionSeams(), vision: true, characters: 100)
        XCTAssertTrue(payload.text.hasPrefix("Contact: NNN"))
        XCTAssertLessThan(payload.text.count, 150)
        XCTAssertTrue(payload.attachments.isEmpty)
    }

    func testAPhotoAttachesWhenTheModelSeesAndNamesItWhenNot() async {
        var seams = MentionSeams()
        seams.photoImages = { ref in ref == "photo:1" ? [Attachment(filename: "IMG_0001.HEIC", image: ImageSource(mediaType: "image/jpeg", base64Data: "aGk="))] : [] }
        let item = MentionItem(group: .photos, title: "IMG_0001.HEIC", detail: "", ref: "photo:1")
        let seen = await MentionCategories.payload(for: item, seams: seams, vision: true, characters: 500)
        XCTAssertEqual(seen.attachments.map(\.filename), ["IMG_0001.HEIC"])
        let blind = await MentionCategories.payload(for: item, seams: seams, vision: false, characters: 500)
        XCTAssertTrue(blind.attachments.isEmpty && blind.text.contains("IMG_0001.HEIC") && blind.text.contains("cannot see"))
        let lost = MentionItem(group: .photos, title: "Trip", detail: "", ref: "album:9")
        let empty = await MentionCategories.payload(for: lost, seams: seams, vision: true, characters: 500)
        XCTAssertTrue(empty.attachments.isEmpty && empty.text.contains("could not be loaded"))
    }

    func testAWindowGivesItsNameAndAScreenshotWhenTheModelSees() async {
        var seams = seams()
        seams.windowImage = { info in Attachment(filename: info.owner, image: ImageSource(mediaType: "image/jpeg", base64Data: "aGk=")) }
        let item = MentionItem(group: .windows, title: "Safari: Budget", detail: "Open now", ref: "7")
        let seen = await MentionCategories.payload(for: item, seams: seams, vision: true, characters: 500)
        XCTAssertEqual(seen.text, "The \"Budget\" window of Safari (bundle com.apple.Safari)")
        XCTAssertEqual(seen.attachments.map(\.filename), ["Safari"])
        let blind = await MentionCategories.payload(for: item, seams: seams, vision: false, characters: 500)
        XCTAssertTrue(blind.attachments.isEmpty && !blind.text.isEmpty)
        let untitled = await MentionCategories.payload(for: MentionItem(group: .windows, title: "Finder", detail: "", ref: "8"), seams: seams, vision: false, characters: 500)
        XCTAssertEqual(untitled.text, "A window of Finder (bundle com.apple.finder)")
        let closed = await MentionCategories.payload(for: MentionItem(group: .windows, title: "Old", detail: "", ref: "99"), seams: seams, vision: true, characters: 500)
        XCTAssertEqual(closed.text, "[Old has closed]")
    }

    func testAnInertSeamSetIsDeniedAndEmpty() async {
        let items = await MentionCategories.items(for: "x", seams: MentionSeams())
        XCTAssertEqual(items.map(\.access), [.denied, .denied, .denied])
    }
}

private extension SavedAttachment {
    static func fixture(_ id: String, name: String?, date: Date) -> SavedAttachment { SavedAttachment(id: id, name: name, date: date) }
}
