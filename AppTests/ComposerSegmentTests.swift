@testable import Rick
import Foundation
import RChat
import REngine
import RHome
import RModels
import RStore
import XCTest

@MainActor
final class ComposerSegmentTests: XCTestCase {
    private let picture = Attachment(filename: "shot.png", image: ImageSource(mediaType: "image/png", base64Data: "aGk="))
    private let notes = Attachment(filename: "notes.md", text: "line one\nline two")
    private let slack = Mention(kind: .app, name: "Slack", text: "Use the Slack app")
    private let plan = Mention(kind: .skill, name: "plan", text: "$plan")

    private func makeChat() throws -> (ChatStore, URL, RickDatabase) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-composer-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root, database)
    }

    func testBlocksKeepTheOrderTheDraftWasWrittenIn() {
        let draft: [ComposerSegment] = [.text("compare "), .attachment(picture), .text(" with "), .mention(slack), .text(" now")]
        var named = picture.image!
        named.name = "shot.png"
        XCTAssertEqual(ComposerSegment.blocks(from: draft), [.text("compare "), .image(named), .text(" with "), .mention(slack), .text(" now")])
    }

    func testAdjacentTextMergesAndOnlyTheOuterWhitespaceIsTrimmed() {
        let draft: [ComposerSegment] = [.text("  a"), .text(" b "), .attachment(picture), .text("  c  "), .text("\n")]
        let blocks = ComposerSegment.blocks(from: draft)
        guard case .text(let first) = blocks.first, case .text(let last) = blocks.last else { return XCTFail("expected text at both ends") }
        XCTAssertEqual(first, "a b ")
        XCTAssertEqual(last, "  c")
        XCTAssertEqual(blocks.count, 3)
    }

    func testAFileSendsAsTheAttachedFileBlockAndAnEmptyDraftSendsNothing() {
        XCTAssertEqual(ComposerSegment.blocks(from: [.attachment(notes), .text(" ")]), [.text("Attached file: notes.md\nline one\nline two")])
        XCTAssertTrue(ComposerSegment.blocks(from: []).isEmpty)
        XCTAssertTrue(ComposerSegment.blocks(from: [.text(" \n ")]).isEmpty)
    }

    func testSavedContentShowsAsChipsInOrder() {
        let image = ImageSource(mediaType: "image/png", base64Data: "aGk=", name: "shot.png")
        let content: [ContentBlock] = [.text("compare"), .image(image), .text("Attached file: notes.md\nbody"), .mention(slack), .thinking("hm", signature: nil), .text("now")]
        let segments = ComposerSegment.segments(from: content)
        XCTAssertEqual(segments.count, 5)
        guard case .attachment(let shot) = segments[1], case .attachment(let file) = segments[2] else { return XCTFail("expected chips") }
        XCTAssertEqual(shot.filename, "shot.png")
        XCTAssertEqual(shot.image, image)
        XCTAssertEqual(file.filename, "notes.md")
        XCTAssertEqual(file.text, "body")
        XCTAssertEqual(ComposerSegment.labelText(of: segments), "compareshot.pngnotes.mdSlacknow")
        XCTAssertEqual(ComposerSegment.blocks(from: segments), [.text("compare"), .image(image), .text("Attached file: notes.md\nbody"), .mention(slack), .text("now")])
    }

    func testAnImageSavedBeforeNamesExistedHasNoBubbleChip() {
        let old: [ContentBlock] = [.text("look"), .image(ImageSource(mediaType: "image/png", base64Data: "aGk="))]
        let row = DisplayMessage.user(id: "m", content: old)
        XCTAssertEqual(row.images.count, 1)
        XCTAssertEqual(row.text, "lookImage")
        XCTAssertEqual(row.bubbleSegments, [.text("look")])
        XCTAssertTrue(DisplayMessage.user(id: "i", content: [old[1]]).bubbleSegments.isEmpty)
    }

    func testTypingKeepsEveryChipAndEditsTheRunItBelongsTo() {
        var draft: [ComposerSegment] = [.text("compare "), .attachment(picture), .text(" with")]
        XCTAssertEqual(draft.text, "compare  with")
        draft.setText("compare  with it")
        XCTAssertEqual(draft, [.text("compare "), .attachment(picture), .text(" with it")])
        draft.setText("compare X with it")
        XCTAssertEqual(draft, [.text("compare "), .attachment(picture), .text("X with it")], "a pure insertion goes after the chips at that spot")
        XCTAssertEqual(draft.filter(\.isChip).count, 1)
        draft.setText("")
        XCTAssertEqual(draft, [.attachment(picture)])
        draft.setText("again")
        XCTAssertEqual(draft, [.attachment(picture), .text("again")])
    }

    func testAnEditAcrossAChipRemovesTextOnBothSides() {
        var draft: [ComposerSegment] = [.text("ab"), .mention(slack), .text("cd")]
        draft.setText("ad")
        XCTAssertEqual(draft, [.text("a"), .mention(slack), .text("d")])
    }

    func testInsertGoesAtTheTextOffsetAfterChipsAlreadyThere() {
        var draft: [ComposerSegment] = [.text("a "), .attachment(picture), .text("tail")]
        draft.insert([.mention(plan), .text(" ")], atTextOffset: 2)
        XCTAssertEqual(draft, [.text("a "), .attachment(picture), .mention(plan), .text(" tail")])
        draft.insert([.mention(slack)], atTextOffset: 3)
        XCTAssertEqual(draft, [.text("a "), .attachment(picture), .mention(plan), .text(" "), .mention(slack), .text("tail")])
        var split: [ComposerSegment] = [.text("compare now")]
        split.insert([.attachment(picture), .text(" ")], atTextOffset: 8)
        XCTAssertEqual(split, [.text("compare "), .attachment(picture), .text(" now")])
        var empty: [ComposerSegment] = []
        empty.insert([.mention(plan)], atTextOffset: 40)
        XCTAssertEqual(empty, [.mention(plan)])
    }

    func testTheTextFieldNeverDropsChips() throws {
        let (chat, root, _) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.input = "describe"
        chat.addAttachment(picture)
        chat.insert([.mention(plan), .text(" ")], atTextOffset: 3)
        chat.input += " it"
        XCTAssertEqual(chat.attachments.map(\.filename), ["shot.png"])
        XCTAssertEqual(chat.draft.filter(\.isChip).count, 2)
        XCTAssertEqual(chat.input, "des cribe  it")
        chat.appendText("!")
        XCTAssertTrue(chat.input.hasSuffix("it!"))
        XCTAssertTrue(chat.hasDraft, "text and chips together are a sendable draft")
        chat.input = ""
        XCTAssertTrue(chat.hasDraft, "chips are still a draft")
        chat.draft = []
        XCTAssertFalse(chat.hasDraft)
        XCTAssertFalse(chat.canSend)
    }

    func testRemovingTheOnlyChipLeavesNoDraft() throws {
        let (chat, root, _) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.addAttachment(picture)
        XCTAssertTrue(chat.hasDraft)
        chat.draft.removeAll(where: \.isChip)
        XCTAssertEqual(chat.draft, [.text(" ")])
        XCTAssertFalse(chat.hasDraft, "the space that followed the chip is not a draft")
        chat.input = "hi"
        XCTAssertTrue(chat.hasDraft)
    }

    func testASkillChipAnywhereActivatesItAndTheTextFallbackStillWorks() {
        XCTAssertEqual(TurnRunner.skillName(in: [.text("please run it"), .mention(plan), .text("now")]), "plan")
        XCTAssertEqual(TurnRunner.skillName(in: [.text("$review this"), .mention(slack)]), "review")
        XCTAssertNil(TurnRunner.skillName(in: [.text("review this"), .mention(slack)]))
    }

    func testSendingOrdersTheBlocksAsWritten() throws {
        let (chat, root, _) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.draft = [.text("compare "), .attachment(picture), .text(" with "), .mention(slack), .text(" now ")]
        let blocks = ComposerSegment.blocks(from: chat.draft)
        XCTAssertEqual(blocks.count, 5)
        XCTAssertEqual(blocks.typedWords, "compare \n with \nUse the Slack app\n now")
    }

    func testAFailedSendBringsBackTheWholeDraftChipsIncluded() async throws {
        let (chat, root, database) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        try chat.core.setModel(.apple)
        try XCTSkipUnless(chat.core.canChat, "A model is needed for the send to start.")
        try await database.writer.write { try $0.execute(sql: "DROP TABLE message; DROP TABLE segment") }
        let draft: [ComposerSegment] = [.text("compare "), .attachment(picture), .text(" with "), .mention(slack), .text(" now")]
        chat.draft = draft
        chat.send()
        await chat.finishPendingResponse()
        XCTAssertEqual(chat.draft, draft)
        XCTAssertTrue(chat.showsFailure)
    }

    func testDictationBehindAChipDraftKeepsTheChipWhenItCannotBeSent() throws {
        let (chat, root, _) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        try XCTSkipIf(chat.core.canChat, "A usable model would start a real reply.")
        chat.draft = [.attachment(picture)]
        XCTAssertFalse(chat.sendDictation("spoken"))
        XCTAssertEqual(chat.draft, [.attachment(picture), .text("spoken")])
    }
}
