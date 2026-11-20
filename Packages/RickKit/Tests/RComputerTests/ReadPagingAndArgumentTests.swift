import Foundation
import Testing
@testable import RChat
@testable import RComputer

private func row(_ index: Int, _ role: String, _ label: String, focused: Bool = false) -> SnapshotRow {
    SnapshotRow(token: "s00000001:\(index)", role: role, label: label, focused: focused, index: index)
}

@Test func pagesHoldAtMostTheRowsAndCharactersAndEachHoldsOneRowAtLeast() {
    #expect(AppControl.pageRanges(weights: Array(repeating: 10, count: 7), rows: 3, characters: 1_000) == [0..<3, 3..<6, 6..<7])
    #expect(AppControl.pageRanges(weights: Array(repeating: 10, count: 7), rows: 100, characters: 25) == [0..<2, 2..<4, 4..<6, 6..<7])
    #expect(AppControl.pageRanges(weights: [500, 10], rows: 5, characters: 100) == [0..<1, 1..<2], "a row longer than a page still gets one")
    #expect(AppControl.pageRanges(weights: [], rows: 5, characters: 100).isEmpty)
}

@MainActor @Test func controlsAndTheFocusedRowsSurroundingsComeBeforePlainTextWhenAReadIsCut() {
    var rows = (0..<30).map { row($0, "AXStaticText", "Text \($0)") }
    rows[20] = row(20, "AXButton", "Go")
    rows[3] = row(3, "AXTextField", "Name")
    rows[25] = row(25, "AXStaticText", "Focused text", focused: true)
    let first = AppControl.page(of: rows, query: "", number: 1, limit: 14, characters: 10_000)
    #expect(first.pages == 3 && first.total == 30 && first.first == 1)
    #expect(first.lines.contains { $0.contains("| Go") } && first.lines.contains { $0.contains("| Name") } && first.lines.contains { $0.contains("Focused text") })
    #expect(first.lines.contains { $0.contains("Text 23") } && first.lines.contains { $0.contains("Text 27") }, "the focused row keeps its neighbours")
    #expect(!first.lines.contains { $0.contains("Text 10") })
    #expect(first.lines == first.lines.sorted { token($0) < token($1) }, "a page reads in tree order")
    #expect(AppControl.page(of: rows, query: "", number: 1, limit: 14, characters: 10_000) == first, "the same rows give the same page")
    let every = (1...3).flatMap { AppControl.page(of: rows, query: "", number: $0, limit: 14, characters: 10_000).lines }
    #expect(Set(every).count == 30 && every.count == 30, "the pages together hold every row once")
}

private func token(_ line: String) -> Int { Int(line.split(separator: " ").first.flatMap { $0.split(separator: ":").last } ?? "") ?? -1 }

@MainActor @Test func aQueryPagesMatchesFirstAndNothingIsSaidAboutAPageThatFits() {
    let rows = (0..<12).map { row($0, "AXStaticText", $0 == 9 ? "Swift" : "Row \($0)") }
    let hit = AppControl.page(of: rows, query: "swift", number: 1, limit: 4, characters: 10_000)
    #expect(hit.matched == 1 && hit.lines.first?.contains("Swift") == true)
    let whole = AppControl.page(of: rows, query: "", number: 1, limit: 50, characters: 10_000)
    #expect(AppControl.pageLines(whole, query: "", truncated: false) == whole.lines, "a read that fits has no paging note")
    #expect(AppControl.pageLines(whole, query: "", truncated: true).last?.contains("cut at its row limit") == true)
    let cut = AppControl.pageLines(hit, query: "swift", truncated: false)
    #expect(cut.first?.contains("matching \"swift\" first") == true && cut.last?.contains("Pass page 2") == true)
}

@Test func placeholderWordsAreAbsentArguments() {
    for word in ["", " ", "none", "None", "NULL", "nil", "undefined", " n/a "] { #expect(word.isPlaceholderArgument, "\(word)") }
    for word in ["Save", "0", "nonexistent", "s0000002a:11"] { #expect(!word.isPlaceholderArgument, "\(word)") }
}

@Test func aRequestFullOfPlaceholdersIsTheRequestWithNoneOfThem() {
    let filled = ComputerAction(action: .get_window_state, app: "none", window: 0, element_token: "null", text: "undefined", keys: "nil", x: 0, y: 0, end_x: 0, end_y: 0, amount: 0, page: 0).normalized
    #expect(filled.appName.isEmpty && filled.token.isEmpty && filled.body.isEmpty && filled.keyChord.isEmpty)
    #expect(filled.x == nil && filled.y == nil && filled.end_x == nil && filled.end_y == nil && filled.amount == nil && filled.page == nil)
    #expect(filled.fingerprint == ComputerAction(action: .get_window_state).fingerprint, "so a placeholder request and a plain one are one request")
}

@Test func realValuesSurviveNormalisingIncludingTextThatIsAWord() {
    let typed = ComputerAction(action: .type, app: "Notes", element_token: "s00000001:4", text: "none", x: 0, y: 0, amount: 3).normalized
    #expect(typed.text == "none" && typed.element_token == "s00000001:4" && typed.amount == 3, "typing the word none types it")
    #expect(typed.x == 0 && typed.y == 0, "0,0 beside an element is left alone")
    let aimed = ComputerAction(action: .click, app: "Notes", x: 0, y: 40).normalized
    #expect(aimed.x == 0 && aimed.y == 40)
    #expect(ComputerAction(action: .menu, text: "None").normalized.text == "None")
}

@Test func theAuditResultCarriesTheVerdictRouteAndTime() {
    let verdict = ActionVerdict.text(effect: "confirmed", route: "accessibility", summary: "Done", hint: nil, next: nil, code: nil)
    let done = AppControl.auditResult(verdict, since: .now)
    #expect(done.hasPrefix("effect=confirmed route=accessibility ms=") && !done.contains("error_code") && !done.contains("delivery"))
    let refused = AppControl.auditResult(ActionVerdict.text(effect: "refused", route: "none", summary: "NOT performed", hint: nil, next: nil, code: "other_space"), since: .now)
    #expect(refused.contains("effect=refused") && refused.contains("error_code=other_space"))
    #expect(AppControl.auditResult("Alpha window 11, snapshot s00000001. rows", since: .now).hasPrefix("effect=read ms="))
}

@Test func aFloorLiftsAResultBudgetButNeverPastTheCeiling() {
    let budget = ResultBudget(contextTokens: 8_192)
    let text = String(repeating: "x", count: 20_000)
    #expect(budget.cap(text).count < 5_000)
    #expect(budget.cap(text, floor: 12_000).hasPrefix(String(repeating: "x", count: 12_000)) && budget.cap(text, floor: 12_000).count < 12_200)
    #expect(budget.cap(text, ceiling: 100, floor: 12_000).count < 300)
}
