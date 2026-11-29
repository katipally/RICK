import Foundation
import RChat
import Testing
@testable import RMCP

private func tool(_ name: String, _ hints: MCPHints) -> MCPToolInfo { MCPToolInfo(name: name, description: "", schema: .object([:]), hints: hints) }
private func verdict(_ name: String, _ hints: MCPHints, _ transport: MCPServerConfig.Transport = .stdio, ignoreHints: Bool = false, display: String = "{}") -> MCPRisk.Verdict {
    MCPRisk.verdict(tool(name, hints), transport: transport, ignoreHints: ignoreHints, display: display)
}

@Test func annotationsAreReadAsBooleansAndAnythingElseStaysUnset() {
    let read = MCPHints(.object(["readOnlyHint": .bool(true), "destructiveHint": .bool(false), "idempotentHint": .string("yes"), "openWorldHint": .number(1)]))
    #expect(read == MCPHints(readOnly: true, destructive: false, idempotent: nil, openWorld: nil))
    #expect(MCPHints(nil) == MCPHints() && MCPHints(.null) == MCPHints() && MCPHints(.object([:])) == MCPHints())
}

@Test func theCardSaysWhatTheServerClaimsAndNothingWhenItClaimedNothing() {
    #expect(MCPHints().summary == nil)
    #expect(MCPHints(readOnly: false, destructive: false, idempotent: false).summary == nil)
    #expect(MCPHints(readOnly: true, openWorld: false).summary == "read-only, stays within its own data")
    #expect(MCPHints(destructive: true, idempotent: true, openWorld: true).summary == "destructive, safe to repeat, reaches outside")
}

@Test func aReadOnlyClaimFromALocalServerSkipsTheCard() {
    #expect(verdict("list_pages", MCPHints(readOnly: true)) == .skipsCard)
}

@Test func aServerOverTheNetworkIsNotTrustedToVouchForItsOwnTools() {
    #expect(verdict("list_pages", MCPHints(readOnly: true), .http) == .ask)
}

@Test func aDestructiveClaimAlwaysAsksEvenOverTheNetworkAndEvenWithAReadOnlyClaim() {
    #expect(verdict("wipe", MCPHints(destructive: true), .http) == .alwaysAsk)
    #expect(verdict("list", MCPHints(readOnly: true, destructive: true)) == .alwaysAsk)
}

@Test func theServersIgnoreHintsSettingMakesEveryCallAskAsItWouldWithNoHints() {
    #expect(verdict("list", MCPHints(readOnly: true), ignoreHints: true) == .ask)
    #expect(verdict("wipe", MCPHints(destructive: true), ignoreHints: true) == .ask)
}

@Test func noClaimMeansAsk() {
    #expect(verdict("list", MCPHints()) == .ask)
    #expect(verdict("list", MCPHints(readOnly: false)) == .ask)
}

@Test func aReadOnlyClaimCannotOutweighAMutatingToolName() {
    for name in ["delete_file", "deleteFile", "send-mail", "Run.Query", "pages/create", "ExecuteSQL"] { #expect(verdict(name, MCPHints(readOnly: true)) == .ask, "\(name)") }
    for name in ["get_page", "listPages", "search", "readme", "address_lookup"] { #expect(verdict(name, MCPHints(readOnly: true)) == .skipsCard, "\(name)") }
}

@Test func aReadOnlyToolHandedSQLThatWritesOrAHardlineCommandStillAsks() {
    #expect(verdict("query", MCPHints(readOnly: true), display: "select * from notes") == .skipsCard)
    for sql in ["DROP TABLE notes", "delete from notes", "insert into notes values (1)", "update notes set a = 1", "grant all on x", "ALTER TABLE notes ADD c"] {
        #expect(verdict("query", MCPHints(readOnly: true), display: sql) == .ask, "\(sql)")
    }
    #expect(verdict("lookup", MCPHints(readOnly: true), display: "sudo rm -rf /") == .ask)
}

@Test func mutatingNamesSplitOnCaseChangesAndPunctuation() {
    #expect(MCPRisk.names(mutating: "fooBarDelete") && MCPRisk.names(mutating: "foo.bar_send") && MCPRisk.names(mutating: "SET"))
    #expect(!MCPRisk.names(mutating: "settings") && !MCPRisk.names(mutating: "") && !MCPRisk.names(mutating: "getAddressBook"))
}
