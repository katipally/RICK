import Foundation
import Testing
@testable import RChat
@testable import RCore

private func refused(_ json: String) -> String? {
    do { _ = try WidgetTree(json: json); return nil } catch { return (error as? WidgetError)?.message }
}

private let volume = WidgetAction(tool: "system", args: ["action": "volume", "value": 30])

private let setting = #"""
{"type":"col","children":[
 {"type":"button","mode":"toggle","text":"Dark mode","action":"dark","value":0,"run":{"tool":"system","args":{"action":"dark_mode","value":"$value"}},"undo":{"tool":"system","args":{"action":"dark_mode","value":false}}},
 {"type":"slider","mode":"stepper","name":"vol","text":"Volume","min":0,"max":100,"value":20,"step":10,"run":{"tool":"system","args":{"action":"volume","value":"$value"}}},
 {"type":"choice","mode":"segments","name":"size","items":[{"title":"S"},{"title":"M"}],"run":{"tool":"prefs","args":{"size":"$value"}}},
 {"type":"button","text":"Open","action":"open","run":{"tool":"files","args":{"action":"list","path":"~"}}}]}
"""#

@Test func aCardWithActionsRoundTripsThroughJSONAndKeepsEveryAction() throws {
    let tree = try WidgetTree(json: setting)
    let again = try JSONDecoder().decode(WidgetTree.self, from: JSONEncoder().encode(tree))
    #expect(again == tree)
    let toggle = try #require(tree.nodes.first { $0.mode == .toggle })
    #expect(toggle.run?.tool == "system" && toggle.undo?.args["value"] == .flag(false))
    let card = WidgetCard(id: "w1", tree: tree, fallback: WidgetCard.fallback("", for: tree))
    #expect(try JSONDecoder().decode(WidgetCard.self, from: JSONEncoder().encode(card)) == card)
    #expect(card.fallback.contains("[Dark mode] (off)"))
}

@Test func aTapTakesItsPartsValueIntoTheCall() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: setting), fallback: "")
    #expect(card.run("dark", value: "true")?.action.json == #"{"action":"dark_mode","value":true}"#)
    #expect(card.run("vol", value: "40")?.action.json == #"{"action":"volume","value":40}"#)
    #expect(card.run("size", value: "M")?.action.json == #"{"size":"M"}"#)
    #expect(card.run("open")?.action.json == #"{"action":"list","path":"~"}"#)
    #expect(card.run("dark", value: "true")?.undo?.json == #"{"action":"dark_mode","value":false}"#)
    #expect(card.run("vol") == nil, "a field with no value runs nothing")
    #expect(card.run("nope") == nil)
    #expect(volume.summary == "system action=volume value=30")
}

@Test func aButtonWithoutARunStillOnlyMakesAMessage() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: #"{"type":"button","text":"Move it","action":"move","payload":{"event":"budget"}}"#), fallback: "")
    #expect(card.run("move") == nil)
    #expect(card.press("move")?.contains("action move on card w1") == true)
}

@Test func anActionThatCouldSmuggleOrLoopIsRefusedInWordsTheModelCanActOn() {
    func button(_ extra: String) -> String { #"{"type":"button","text":"Go","action":"go",\#(extra)}"# }
    let bad = [
        button(#""run":{"tool":"card","args":{}}"#),
        button(#""run":{"tool":"a b","args":{}}"#),
        button(#""run":{"tool":"files","args":{"x":"$value"}}"#),
        button(#""undo":{"tool":"files","args":{}}"#),
        button(#""run":{"tool":"files","args":{"p":"\#(String(repeating: "p", count: WidgetLimits.actionPayload + 1))"}}"#),
        button(#""run":{"tool":"files","args":{"p":{"nested":1}}}"#),
        button(#""run":{"tool":"files"},"to":"soon""#),
        #"{"type":"text","text":"x","run":{"tool":"files"}}"#,
        #"{"type":"slider","name":"s","min":0,"max":9,"run":{"tool":"files","args":{"v":"$value"}}}"#,
        #"{"type":"choice","mode":"checks","name":"c","items":[{"title":"a"}],"run":{"tool":"files","args":{"v":"$value"}}}"#,
        #"{"type":"slider","mode":"stepper","name":"s","min":0,"max":9,"run":{"tool":"files"}}"#,
        #"{"type":"button","mode":"toggle","text":"T","action":"t","value":2,"run":{"tool":"files","args":{"v":"$value"}}}"#,
        #"{"type":"button","mode":"toggle","text":"T","action":"t"}"#
    ]
    for json in bad { #expect(refused(json)?.isEmpty == false, "\(json)") }
    #expect(refused(button(#""run":{"tool":"files","args":{"action":"list"}},"to":"2026-11-04T09:30:00Z""#)) == nil)
}

@Test func secretsInAnActionAreHiddenOnTheWayIn() throws {
    let tree = try WidgetTree(json: #"{"type":"button","text":"Go","action":"go","run":{"tool":"files","args":{"text":"sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"}}}"#)
    #expect(tree.root.run?.args["text"] == .text(WidgetNode.hidden))
}

@Test func aNoticeIsACompactCardWithAnUndoThatExpires() throws {
    let now = Date(timeIntervalSince1970: 1_793_696_400)
    let tree = try WidgetTree.notice("Dark mode on", undo: volume, now: now)
    let undo = try #require(tree.nodes.first { $0.action == "undo" })
    #expect(undo.run == volume && undo.to == WidgetDates.string(from: now.addingTimeInterval(WidgetTree.undoWindow)))
    #expect(tree.isCompact && WidgetCard.fallback("", for: tree).hasPrefix("Success: Dark mode on"))
    let card = WidgetCard(id: "w1", tree: tree, fallback: "")
    #expect(card.run("undo")?.action == volume)
    #expect(try WidgetTree.notice("Done").nodes.count == 1)
}

@Test func smallnessIsMeasuredFromTheCardNotItsAuthor() throws {
    func compact(_ json: String) throws -> Bool { try WidgetTree(json: json).isCompact }
    #expect(try compact(setting), "four controls fit")
    #expect(try compact(#"{"type":"col","children":[\#(setting),{"type":"text","text":"x"}]}"#) == false, "five lines are more than a pill holds")
    #expect(try compact(#"{"type":"button","mode":"toggle","text":"Dark mode","action":"d","run":{"tool":"system","args":{"v":"$value"}}}"#))
    #expect(try compact(#"{"type":"callout","tone":"success","text":"Saved","children":[{"type":"row","children":[{"type":"button","text":"A","action":"a"},{"type":"button","text":"B","action":"b"}]}]}"#))
    #expect(try compact(#"{"type":"table","columns":["a"],"rows":[["1"]]}"#))
    #expect(try compact(#"{"type":"table","columns":["a"],"rows":[["1"],["2"],["3"],["4"]]}"#) == false)
    #expect(try compact(#"{"type":"chart","points":[{"label":"a","value":1}]}"#) == false)
    #expect(try compact(#"{"type":"html","html":"<p>x</p>"}"#) == false)
    #expect(try compact(#"{"type":"text","text":"\#(String(repeating: "word ", count: 120))"}"#) == false)
    #expect(try compact(#"{"type":"list","items":[{"title":"a"},{"title":"b"},{"title":"c"},{"title":"d"},{"title":"e"}]}"#) == false)
    #expect(try compact(#"{"type":"list","source":{"kind":"calendar"}}"#) == false)
    let wide = "[" + Array(repeating: #"{"type":"text","text":"a"}"#, count: WidgetTree.compactNodes + 1).joined(separator: ",") + "]"
    #expect(try compact(#"{"type":"row","children":\#(wide)}"#) == false, "many parts are not small even when a row lays them side by side")
}

@Test func aReplyWithNoTextIsSpokenFromItsCardsAndOneWithTextIsNotSpokenTwice() throws {
    let tree = try WidgetTree.notice("Dark mode on")
    var reply = Reply()
    reply.apply(.widget(id: "w1", tree: tree, fallback: "Dark mode is on."))
    #expect(reply.spoken == "Dark mode is on.")
    reply.apply(.textSnapshot(text: "Done."))
    #expect(reply.spoken == "Done.")
}

@Test func aStepperValueThatIsNotAFiniteNumberNeverBecomesAnAction() throws {
    let card = WidgetCard(id: "w1", tree: try WidgetTree(json: setting), fallback: "")
    for text in ["nan", "inf", "-inf", "1e999", "NaN", "Infinity", "", "abc"] { #expect(card.run("vol", value: text) == nil, "\(text)") }
    #expect(card.run("vol", value: "30")?.action.args["value"] == .number(30))
}

@Test func theTextRetryOfAnActionKeepsEveryDigitOfANumber() {
    let action = WidgetAction(tool: "t", args: ["a": .number(0.001), "b": .number(30), "c": .number(1234.5678), "d": .flag(true), "e": .number(-2), "f": .number(1e20)])
    let text = action.textJSON
    for part in [#""a":"0.001""#, #""b":"30""#, #""c":"1234.5678""#, #""d":"true""#, #""e":"-2""#, #""f":"1e+20""#] { #expect(text.contains(part), "\(part) in \(text)") }
}

@Test func aButtonThatExpiresCarriesItsTimeInItsRun() throws {
    let tree = try WidgetTree.notice("Done", undo: WidgetAction(tool: "t"))
    let run = try #require(WidgetCard(id: "w", tree: tree, fallback: "").run("undo"))
    let expiry = try #require(run.expiry)
    #expect(abs(expiry.timeIntervalSinceNow - WidgetTree.undoWindow) < 60)
}
