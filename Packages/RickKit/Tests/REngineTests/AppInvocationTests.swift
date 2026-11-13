import Foundation
import Testing
@testable import RCLI

struct AppInvocationTests {
    private func parse(_ words: String...) throws -> AppInvocation? { try AppInvocation.parse(words) }

    @Test func engineHostWordsAreNotAppCommands() throws {
        for word in ["start", "stop", "status", "login"] { #expect(try parse(word) == nil) }
        #expect(try AppInvocation.parse([]) == nil)
    }

    @Test func listAndHelpForms() throws {
        #expect(try parse("list")?.kind == .list)
        #expect(try parse("list", "--json")?.json == true)
        #expect(try parse("keynote")?.kind == .help(app: "keynote", command: nil))
        #expect(try parse("keynote", "--help")?.kind == .help(app: "keynote", command: nil))
        #expect(try parse("keynote", "new-presentation", "-h")?.kind == .help(app: "keynote", command: "new-presentation"))
    }

    @Test func runTakesOptionsAsValuesOrSwitches() throws {
        let call = try parse("notes", "add-note", "--title", "Buy milk", "--body=a=b", "--pinned", "--folder", "Home", "--json")
        #expect(call?.kind == .run(app: "notes", command: "add-note", options: ["title": "Buy milk", "body": "a=b", "pinned": "true", "folder": "Home"]))
        #expect(call?.json == true)
        #expect(try parse("notes", "add-note", "--title=--x")?.kind == .run(app: "notes", command: "add-note", options: ["title": "--x"]))
    }

    @Test func aSwitchNeverSwallowsALaterWord() throws {
        #expect(try parse("notes", "--pinned", "add-note")?.kind == .run(app: "notes", command: "add-note", options: ["pinned": "true"]))
        #expect(try parse("notes", "--title=Hi", "add-note")?.kind == .run(app: "notes", command: "add-note", options: ["title": "Hi"]))
        #expect(try parse("notes", "add-note", "--pinned", "--title", "x")?.kind == .run(app: "notes", command: "add-note", options: ["pinned": "true", "title": "x"]))
        #expect(throws: Args.Invalid.self) { try parse("notes", "--title", "Hi", "add-note", "extra") }
    }

    @Test func anAppNamedLikeAHostWordIsReachedByBundleID() throws {
        #expect(try parse("status") == nil)
        #expect(try parse("id:status")?.kind == .help(app: "id:status", command: nil))
        #expect(try parse("id:com.example.start", "go", "--now")?.kind == .run(app: "id:com.example.start", command: "go", options: ["now": "true"]))
    }

    @Test func malformedLinesAreUsageErrors() {
        #expect(throws: Args.Invalid.self) { try parse("--json") }
        #expect(throws: Args.Invalid.self) { try parse("notes", "add", "extra") }
        #expect(throws: Args.Invalid.self) { try parse("notes", "add", "--help", "--title", "x") }
    }

    @Test func toolJSONCarriesTheOptionsAsText() throws {
        let call = try #require(try parse("notes", "add-note", "--title", "Hi", "--n", "3"))
        let object = try #require(JSONSerialization.jsonObject(with: Data(call.toolJSON.utf8)) as? [String: String])
        #expect(object["action"] == "run" && object["app"] == "notes" && object["command"] == "add-note")
        #expect(try JSONSerialization.jsonObject(with: Data(#require(object["argsJSON"]).utf8)) as? [String: String] == ["title": "Hi", "n": "3"])
        #expect(try parse("list")?.toolJSON == #"{"action":"list"}"#)
        #expect(try parse("notes", "--help")?.toolJSON == #"{"action":"help","app":"notes"}"#)
    }

    @Test func aFailedEffectIsAFailedProcess() {
        #expect(AppInvocation.failed("effect: failed\nhint: x") && AppInvocation.failed("effect: refused") && !AppInvocation.failed("effect: done\nok") && !AppInvocation.failed("Keynote (x): y"))
    }
}
