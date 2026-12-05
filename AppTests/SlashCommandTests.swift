@testable import Rick
import RChat
import RHome
import RStore
import RTools
import XCTest

@MainActor
final class SlashCommandTests: XCTestCase {
    private func parse(_ text: String) -> String? { SlashTrigger.parse([.text(text)])?.query }

    func testASlashOnlyOpensTheListWhenTheWholeDraftIsTheCommandWord() {
        XCTAssertEqual(parse("/"), "")
        XCTAssertEqual(parse("/rep"), "rep")
        XCTAssertNil(parse("hello /reply"), "not at the start")
        XCTAssertNil(parse(" /reply"), "a leading space is text")
        XCTAssertNil(parse("/reply to Sam"), "a space ends the word, so what follows is a message")
        XCTAssertNil(parse("//reply"), "a doubled slash is a literal slash")
        XCTAssertNil(parse("/Users/me/notes.txt"), "a path is not a command")
        XCTAssertNil(parse("/tmp2"), "digits are not part of a command word")
        XCTAssertNil(parse("and/or"))
        XCTAssertNil(SlashTrigger.parse([]))
        XCTAssertNil(SlashTrigger.parse([.text("/"), .mention(Mention(kind: .skill, name: "x", text: "$x"))]), "a chip makes it a message")
        XCTAssertEqual(SlashTrigger.parse([.text("/ro"), .text("u")])?.query, "rou", "split runs read as one")
    }

    func testALongRunAfterASlashIsPlainTextAndCostsNothingToCheck() {
        XCTAssertNil(parse("/" + String(repeating: "a", count: SlashTrigger.longest + 1)))
        XCTAssertEqual(parse("/" + String(repeating: "a", count: SlashTrigger.longest))?.count, SlashTrigger.longest)
        XCTAssertNil(parse("/" + String(repeating: "word ", count: 20_000)))
    }

    func testTheListMatchesCommandsWithTheSharedPickerRowsAndANameThatMatchesNothingShowsNone() throws {
        XCTAssertEqual(Set(SlashCommand.rows(for: "").map(\.item.title)), ["/reply", "/proofread", "/explain"])
        XCTAssertEqual(SlashCommand.rows(for: "rep").map(\.item.title), ["/reply"])
        XCTAssertEqual(SlashCommand.rows(for: "expl").map(\.item.title), ["/explain"])
        XCTAssertEqual(SlashCommand.command(for: try XCTUnwrap(SlashCommand.rows(for: "expl").first)), .explain)
        XCTAssertEqual(SlashCommand.command(for: try XCTUnwrap(SlashCommand.rows(for: "proof").first)), .proofread)
        let row = try XCTUnwrap(SlashCommand.rows(for: "rep").first)
        XCTAssertEqual(row.item.group, .commands)
        XCTAssertEqual(SlashCommand.command(for: row), .reply)
        XCTAssertTrue(SlashCommand.rows(for: "zzz").isEmpty)
        XCTAssertNil(MentionItem.Group.commands.mentionKind, "a command never becomes a chip")
        XCTAssertTrue(SlashTrigger(query: "rep").isSameToken(as: SlashTrigger(query: "re")))
        XCTAssertFalse(SlashTrigger(query: "x").isSameToken(as: SlashTrigger(query: "re")))
    }

    private func store() throws -> (ChatStore, cleanUp: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-slash-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), { try? FileManager.default.removeItem(at: root) })
    }

    func testACardTapCanReachSchedule() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        let result = await chat.core.cardActions.run(WidgetAction(tool: "schedule", args: ["action": "list"]), origin: .cardTap)
        XCTAssertEqual(result.step.status, .done, result.step.result)
        XCTAssertEqual(result.step.call?.result, "Nothing is scheduled.")
    }

    func testAdversarialDraftsNeverOpenTheList() {
        for text in ["/" + String(repeating: "a", count: 100_000), "/" + String(repeating: "\u{0301}", count: 10_000), "/ro\u{0}u", "/\u{202E}reply", "/rou\nrou", "/\u{FF0F}", "/\u{1F600}", "/rou\tx", "/"  + String(repeating: "a", count: 25)] {
            XCTAssertNil(parse(text), String(text.prefix(12)))
        }
    }
}
