import Foundation
import Testing
@testable import RChat

private func texts(_ count: Int, size: Int = 1) -> String {
    let child = #"{"type":"text","text":"\#(String(repeating: "a", count: size))"}"#
    return #"{"type":"col","children":[\#(Array(repeating: child, count: count).joined(separator: ","))]}"#
}

private func refused(_ json: String) -> String? {
    do { _ = try WidgetTree(json: json); return nil } catch { return (error as? WidgetError)?.message }
}

private let schedule = #"""
{"type":"card","id":"top","text":"Afternoon","children":[
 {"type":"list","id":"events","items":[{"title":"Standup","detail":"Running long"},{"title":"Budget review"}]},
 {"type":"input","name":"time","text":"New time","placeholder":"2:00"},
 {"type":"slider","name":"mins","text":"Minutes","min":0,"max":60,"value":15},
 {"type":"button","id":"go","text":"Move it","action":"move","payload":{"event":"budget"}}]}
"""#

@Test func aValidCardDecodesAndKeepsAWordsFormForOtherSurfaces() throws {
    let tree = try WidgetTree(json: schedule)
    #expect(tree.nodes.count == 5)
    let fallback = WidgetCard.fallback("", for: tree)
    #expect(fallback.contains("Afternoon") && fallback.contains("- Standup: Running long") && fallback.contains("[Move it]"))
    #expect(WidgetCard.fallback("Your afternoon.", for: tree) == "Your afternoon.")
    #expect(try JSONDecoder().decode(WidgetTree.self, from: JSONEncoder().encode(tree)) == tree)
}

@Test func anImageOnlyCardIsSpokenByItsCaptionItsSymbolOrItsCount() throws {
    func spoken(_ json: String) throws -> String { WidgetCard.fallback("", for: try WidgetTree(json: json)) }
    #expect(try spoken(#"{"type":"image","symbol":"calendar","text":"Next week"}"#) == "Next week")
    #expect(try spoken(#"{"type":"image","symbol":"calendar.badge.clock"}"#) == "calendar badge clock")
    #expect(try spoken(#"{"type":"row","children":[{"type":"image","symbol":"sun.max"},{"type":"image","symbol":"moon"}]}"#) == "sun max\nmoon")
    #expect(try spoken(#"{"type":"image","mode":"gallery","items":[{"title":"","symbol":"photo"},{"title":"","symbol":"photo"}]}"#) == "Pictures: 2 images")
    #expect(try spoken(#"{"type":"image","mode":"gallery","items":[{"title":"","symbol":"photo"}]}"#) == "Pictures: 1 image")
    #expect(try spoken(#"{"type":"image","mode":"gallery","items":[{"title":"Sunset","symbol":"photo"},{"title":"Dawn","symbol":"photo"}]}"#) == "Pictures: Sunset, Dawn")
    #expect(try spoken(#"{"type":"image","mode":"people","items":[{"title":"Ana"},{"title":"Bo"}]}"#) == "People: Ana, Bo")
    #expect(WidgetCard.fallback("A chart of sales.", for: try WidgetTree(json: #"{"type":"image","symbol":"star"}"#)) == "A chart of sales.")
}

@Test func everyLimitIsRefusedWithAMessageThatNamesIt() throws {
    #expect(refused(texts(1, size: WidgetLimits.bytes))?.contains("32000") == true)
    #expect(refused(texts(WidgetLimits.nodes))?.contains("250") == true)
    #expect(refused(texts(WidgetLimits.nodes - 1)) == nil)
    var deep = #"{"type":"text","text":"x"}"#
    for _ in 0..<WidgetLimits.depth { deep = #"{"type":"col","children":[\#(deep)]}"# }
    #expect(refused(deep)?.contains("10") == true)
    let rows = Array(repeating: #"["a"]"#, count: WidgetLimits.tableRows + 1).joined(separator: ",")
    #expect(refused(#"{"type":"table","columns":["c"],"rows":[\#(rows)]}"#)?.contains("60") == true)
    let points = Array(repeating: #"{"label":"a","value":1}"#, count: WidgetLimits.chartPoints + 1).joined(separator: ",")
    #expect(refused(#"{"type":"chart","points":[\#(points)]}"#)?.contains("100") == true)
    let images = Array(repeating: #"{"type":"image","symbol":"star"}"#, count: WidgetLimits.images + 1).joined(separator: ",")
    #expect(refused(#"{"type":"row","children":[\#(images)]}"#)?.contains("6") == true)
    let payload = String(repeating: "p", count: WidgetLimits.actionPayload)
    #expect(refused(#"{"type":"button","text":"Go","action":"go","payload":{"k":"\#(payload)"}}"#)?.contains("2000") == true)
    #expect(refused(#"{"type":"html","html":"\#(String(repeating: "h", count: WidgetLimits.html + 1))"}"#)?.contains("16000") == true)
}

@Test func listItemsCountTowardsThePartLimit() {
    let items = Array(repeating: #"{"title":"a"}"#, count: WidgetLimits.nodes)
    #expect(refused(#"{"type":"list","items":[\#(items.joined(separator: ","))]}"#) != nil)
}

@Test func malformedAndUnknownPartsAreRefusedInWordsTheModelCanActOn() {
    for json in ["not json", "[]", #"{"type":"carousel"}"#, #"{"type":"button","text":"Go"}"#, #"{"type":"slider","name":"s","min":5,"max":1}"#,
                 #"{"type":"text","text":"x","children":[{"type":"text","text":"y"}]}"#, #"{"type":"progress","value":2}"#, #"{"type":"image","symbol":"a b"}"#,
                 #"{"type":"col","children":[{"type":"input","name":"a"},{"type":"input","name":"a"}]}"#] {
        let message = refused(json)
        #expect(message != nil && !message!.isEmpty, "\(json)")
    }
    #expect(refused(#"{"type":"carousel"}"#)?.contains("text, row, col, card") == true)
}

@Test func oversizedDataIsRefusedWhenItIsDecodedFromAStoredEventToo() throws {
    let big = #"{"type":"col","children":[\#(Array(repeating: #"{"type":"text","text":"a"}"#, count: 300).joined(separator: ","))]}"#
    let stored = #"{"widget":{"id":"w1","tree":\#(big),"fallback":"x"}}"#
    #expect(throws: WidgetError.self) { _ = try JSONDecoder().decode(RickEvent.self, from: Data(stored.utf8)) }
}

@Test func secretsInAnyStringAreHiddenBeforeTheyAreHeld() throws {
    let key = "sk-ant-" + String(repeating: "a1", count: 20)
    let tree = try WidgetTree(json: #"{"type":"col","children":[{"type":"text","text":"key \#(key)"},{"type":"button","text":"Go","action":"go","payload":{"apiToken":"short","note":"hello"}},{"type":"list","items":[{"title":"x","detail":"\#(key)"}]}]}"#)
    let all = String(decoding: try JSONEncoder().encode(tree), as: UTF8.self)
    #expect(!all.contains(key) && all.contains("[hidden]") && all.contains("hello") && !all.contains("short"))
}

@Test func aPatchReplacesOnePartAndTheWholeIsCheckedAgain() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: schedule), fallback: "Your afternoon.")
    let next = try card.applying(WidgetPatch(target: "events", node: WidgetNode(.text, text: "Moved.")), fallback: "Done.")
    #expect(next.tree.nodes.map(\.type) == [.card, .text, .input, .slider, .button] && next.tree.nodes[1].id == "events" && next.fallback == "Done.")
    #expect(try card.applying(WidgetPatch(target: nil, node: WidgetNode(.text, text: "Whole"))).tree.root.text == "Whole")
    #expect(throws: WidgetError.self) { _ = try card.applying(WidgetPatch(target: "missing", node: WidgetNode(.text, text: "x"))) }
    let huge = WidgetNode(.col, children: Array(repeating: WidgetNode(.text, text: "a"), count: WidgetLimits.nodes))
    #expect(throws: WidgetError.self) { _ = try card.applying(WidgetPatch(target: "events", node: huge)) }
}

@Test func aPatchWithAnUnknownTargetListsTheIdsThatExist() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: schedule), fallback: "")
    do { _ = try card.applying(WidgetPatch(target: "nope", node: WidgetNode(.text, text: "x"))); Issue.record("expected a refusal") }
    catch { #expect((error as? WidgetError)?.message.contains("events") == true) }
}

@Test func aPressBecomesAMessageCarryingOnlyTheCardsOwnFields() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: schedule), fallback: "")
    let message = try #require(card.press("move", values: ["time": "2:00", "mins": "30", "injected": "rm -rf"]))
    #expect(message.hasPrefix("I pressed \"Move it\".") && message.contains("time: 2:00") && message.contains("event: budget") && message.contains("card w1") && !message.contains("injected"))
    let typed = WidgetCard.typedWords(message)
    #expect(typed.contains("Move it") && typed.contains("time: 2:00") && !typed.contains("event: budget") && !typed.contains("w1") && !typed.contains("move"))
    #expect(card.press("delete-everything") == nil)
}

@Test func theFoldShowsACardWhereItHappenedAndAppliesItsUpdatesAndSurvivesStorage() throws {
    let tree = try WidgetTree(json: schedule)
    let events: [RickEvent] = [
        .textSnapshot(text: "Here."),
        .widget(id: "w1", tree: tree, fallback: "Your afternoon."),
        .textSnapshot(text: "Here. Anything else?"),
        .widgetUpdate(id: "w1", patch: WidgetPatch(target: "events", node: WidgetNode(.text, text: "Moved.")), fallback: "Moved."),
        .widgetUpdate(id: "gone", patch: WidgetPatch(target: nil, node: WidgetNode(.text, text: "x")), fallback: "")
    ]
    var live = Reply()
    for event in events { live.apply(event) }
    guard case .text("Here.") = live.parts[0], case .widget(let card) = live.parts[1], case .text(" Anything else?") = live.parts[2] else { Issue.record("order \(live.parts)"); return }
    #expect(card.fallback == "Moved." && card.tree.nodes[1].text == "Moved.")
    let replayed = try events.map { try JSONDecoder().decode(RickEvent.self, from: JSONEncoder().encode($0)) }
    var again = Reply()
    for event in replayed { again.apply(event) }
    #expect(again == live)
    live.finish(.complete)
    #expect(Reply(blocks: live.blocks, end: .complete).parts == live.parts)
}

private let newKinds: [(good: String, bad: String)] = [
    (#"{"type":"stat","text":"Revenue","value":12400,"unit":"USD","delta":0.12,"points":[{"label":"a","value":1}]}"#, #"{"type":"stat","text":"Revenue"}"#),
    (#"{"type":"ring","text":"Spend","points":[{"label":"Rent","value":1200},{"label":"Food","value":400}]}"#, #"{"type":"ring","points":[{"label":"Rent","value":-1}]}"#),
    (#"{"type":"timeline","items":[{"title":"Packed","detail":"Warehouse","status":"complete"},{"title":"Shipped","status":"current"}]}"#, #"{"type":"timeline","items":[{"title":"Packed","status":"lost"}]}"#),
    (#"{"type":"callout","tone":"warning","symbol":"exclamationmark.triangle","text":"Disk 92% full","children":[{"type":"text","text":"Clean up"}]}"#, #"{"type":"callout","tone":"loud","text":"x"}"#),
    (#"{"type":"steps","items":[{"title":"Cart"},{"title":"Pay"},{"title":"Ship"},{"title":"Done"}],"value":1}"#, #"{"type":"steps","items":[{"title":"Cart"}],"value":1}"#),
    (#"{"type":"rating","text":"Quality","value":4.5,"max":5}"#, #"{"type":"rating","text":"Quality","value":6}"#),
    (#"{"type":"sources","items":[{"title":"Docs","detail":"example.com","url":"https://example.com/a"},{"title":"Note"}]}"#, #"{"type":"sources","items":[{"title":"Docs","url":"http://example.com"}]}"#),
    (#"{"type":"choice","name":"size","text":"Size","items":[{"title":"S"},{"title":"M"}],"value":1}"#, #"{"type":"choice","name":"size","items":[{"title":"S"}]}"#)
]

@Test func everyNewKindDecodesWhenWellFormedAndIsRefusedWhenNot() throws {
    #expect(newKinds.count == 8)
    for (good, bad) in newKinds {
        let tree = try WidgetTree(json: good)
        #expect(try JSONDecoder().decode(WidgetTree.self, from: JSONEncoder().encode(tree)) == tree, "\(good)")
        let message = refused(bad)
        #expect(message != nil && !message!.isEmpty, "\(bad)")
    }
}

@Test func theNewKindsRefuseTheirOtherEdges() {
    let tooMany = { (n: Int, item: String) in Array(repeating: item, count: n).joined(separator: ",") }
    #expect(refused(#"{"type":"ring","points":[\#(tooMany(13, #"{"label":"a","value":1}"#))]}"#)?.contains("12") == true)
    #expect(refused(#"{"type":"timeline","items":[\#(tooMany(31, #"{"title":"a"}"#))]}"#)?.contains("30") == true)
    #expect(refused(#"{"type":"steps","items":[\#(tooMany(13, #"{"title":"a"}"#))]}"#)?.contains("12") == true)
    #expect(refused(#"{"type":"steps","items":[{"title":"a"},{"title":"b"}],"value":2}"#) != nil)
    #expect(refused(#"{"type":"rating","value":3,"max":11}"#)?.contains("10") == true)
    #expect(refused(#"{"type":"rating","name":"r","text":"Rate"}"#) == nil)
    #expect(refused(#"{"type":"sources","items":[{"title":"a","url":"https:///x"}]}"#)?.contains("https") == true)
    #expect(refused(#"{"type":"choice","name":"c","items":[{"title":"a"},{"title":"a"}]}"#) != nil)
    #expect(refused(#"{"type":"choice","items":[{"title":"a"},{"title":"b"}]}"#) != nil)
    #expect(refused(#"{"type":"stat","text":"x","value":1,"delta":1e999}"#) != nil)
    #expect(refused(#"{"type":"text","text":"x","children":[{"type":"text","text":"y"}]}"#)?.contains("callout") == true)
}

@Test func theNewKindsReadAsOneLineEach() throws {
    func line(_ json: String) throws -> String { try WidgetTree(json: json).text }
    #expect(try line(newKinds[0].good) == "Revenue: 12,400 USD (+12%)")
    #expect(try line(newKinds[1].good) == "Spend: Rent 1,200, Food 400")
    #expect(try line(newKinds[2].good) == "Timeline: Packed (complete), Shipped (current)")
    #expect(try line(newKinds[3].good) == "Warning: Disk 92% full\nClean up")
    #expect(try line(newKinds[4].good) == "Step 2 of 4: Pay")
    #expect(try line(newKinds[5].good) == "Quality: 4.5 of 5")
    #expect(try line(newKinds[6].good) == "Sources: Docs (example.com), Note")
    #expect(try line(newKinds[7].good) == "Size: S, M (selected)")
}

@Test func aPressCarriesARatingAndChoiceValueButNotAnUnnamedRating() throws {
    let tree = try WidgetTree(json: #"{"type":"col","children":[{"type":"rating","name":"stars","text":"Quality"},{"type":"rating","text":"Shown","value":3},{"type":"choice","name":"toppings","items":[{"title":"Ham"},{"title":"Olives"}],"multi":true},{"type":"button","text":"Send","action":"go"}]}"#)
    let message = try #require(WidgetCard(id: "w1", tree: tree, fallback: "").press("go", values: ["stars": "4", "toppings": "Ham, Olives", "": "x"]))
    #expect(message.contains("stars: 4") && message.contains("toppings: Ham, Olives") && !message.contains(": x"))
}
