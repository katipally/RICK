import Foundation
import Testing
@testable import RChat

private let at = Date(timeIntervalSince1970: 1_800_000_000)

private func card(_ source: String = #"{"kind":"calendar"}"#, extra: String = "") -> WidgetTree {
    try! WidgetTree(json: #"{"type":"col","children":[{"type":"text","text":"Next"},{"type":"list","id":"events","source":\#(source)}\#(extra)]}"#)
}

private func reading(_ count: Int, total: Int? = nil) -> SourceReading {
    SourceReading(items: (0..<count).map { .init(title: "Event \($0)", detail: "Today") }, total: total ?? count)
}

private func refused(_ json: String) -> String? {
    do { _ = try WidgetTree(json: json); return nil } catch { return (error as? WidgetError)?.message }
}

@Test func aCardWithNoSourceIsUnchangedByLiveCards() throws {
    let old = #"{"type":"list","items":[{"title":"Standup"}]}"#
    let tree = try WidgetTree(json: old)
    #expect(tree.sources.isEmpty && tree.root.source == nil && tree.root.liveNotes.isEmpty)
    #expect(try String(decoding: JSONEncoder().encode(tree), as: UTF8.self).contains("source") == false)
    #expect(try JSONDecoder().decode(WidgetTree.self, from: Data(old.utf8)) == tree)
    #expect(WidgetCard.fallback("", for: tree) == "- Standup")
}

@Test func whatAModelWritesInALiveListIsDroppedSoOnlyARealReadCanFillIt() throws {
    let tree = card(#"{"kind":"files","target":"~/Rick","asOf":1,"more":99}"#, extra: "")
    let list = tree.nodes.first { $0.id == "events" }!
    #expect(list.items == [] && list.source?.asOf == nil && list.source?.more == nil && list.liveNotes == ["Not available"])
    let claimed = try WidgetTree(json: #"{"type":"list","source":{"kind":"calendar"},"items":[{"title":"Fake meeting"}]}"#)
    #expect(claimed.root.items == [])
}

@Test func aSourceIsRefusedWhereItCouldNotBeDrawnOrBoundedWithAMessageThatNamesTheRule() {
    for json in [#"{"type":"table","columns":["a"],"rows":[],"source":{"kind":"calendar"}}"#,
                 #"{"type":"list","items":[],"source":{"kind":"files"}}"#,
                 #"{"type":"list","items":[],"source":{"kind":"calendar","limit":21}}"#,
                 #"{"type":"list","items":[],"source":{"kind":"calendar","limit":0}}"#,
                 #"{"type":"list","items":[],"source":{"kind":"files","target":"\#(String(repeating: "a", count: 1_025))"}}"#] {
        #expect(refused(json)?.contains("source") == true, "\(json)")
    }
    let five = Array(repeating: #"{"type":"list","items":[],"source":{"kind":"calendar"}}"#, count: WidgetLimits.sources + 1).joined(separator: ",")
    #expect(refused(#"{"type":"col","children":[\#(five)]}"#)?.contains("\(WidgetLimits.sources)") == true)
    #expect(refused(#"{"type":"list","items":[],"source":{"kind":"url","target":"https://example.com"}}"#) != nil)
    #expect(refused(#"{"type":"list","items":[],"source":{"kind":"calendar","limit":20}}"#) == nil)
}

@Test func readingFillsTheListWithItsTimeAndSaysHowManyMoreWereClipped() async {
    let (tree, changed) = await card(#"{"kind":"calendar","limit":3}"#).filled(at: at) { _ in reading(5, total: 12) }
    let list = tree.nodes.first { $0.id == "events" }!
    #expect(changed && list.items?.count == 3 && list.source?.asOf == at && list.source?.more == 9)
    #expect(list.liveNotes.first == "and 9 more" && list.liveNotes.last?.hasPrefix("As of ") == true)
}

@Test func anEmptySourceSaysSoAndAnUnreadableOneKeepsItsLastSnapshotWithItsTime() async {
    let empty = await card().filled(at: at) { _ in reading(0) }.tree
    #expect(empty.nodes.first { $0.id == "events" }!.liveNotes.first == "Nothing to show")
    let snapshot = await card().filled(at: at) { _ in reading(2) }.tree
    let (kept, changed) = await snapshot.filled(at: at.addingTimeInterval(600)) { _ in nil }
    #expect(kept == snapshot && !changed && kept.sources.first?.asOf == at)
    let never = await card().filled(at: at) { _ in nil }
    #expect(never.tree.nodes.first { $0.id == "events" }!.liveNotes == ["Not available"])
}

@Test func theSnapshotSurvivesStorageAndAPhoneDecodesIt() async throws {
    let tree = await card().filled(at: at) { _ in reading(2) }.tree
    let stored = try JSONDecoder().decode(WidgetTree.self, from: JSONEncoder().encode(tree))
    #expect(stored == tree && stored.sources.first?.asOf == at)
}

@Test func valuesAreRedactedLikeAnyOtherWidgetString() async {
    let secret = "sk-ant-api03-" + String(repeating: "a", count: 40)
    let tree = await card().filled(at: at) { _ in SourceReading(items: [.init(title: "Key \(secret)", detail: secret)], total: 1) }.tree
    let item = tree.nodes.first { $0.id == "events" }!.items!.first!
    #expect(!item.title.contains("sk-ant") && item.detail == "[hidden]")
}

@Test func readingsAreClippedSoTheWholeCardKeepsEveryLimitAfterARefresh() async throws {
    let list = #"{"type":"list","items":[],"source":{"kind":"calendar"}}"#
    let lists = Array(repeating: list, count: WidgetLimits.sources).joined(separator: ",")
    let text = #"{"type":"text","text":"a"}"#
    let filler = Array(repeating: text, count: WidgetLimits.nodes - 1 - WidgetLimits.sources - 40).joined(separator: ",")
    let tree = try WidgetTree(json: #"{"type":"col","children":[\#(lists),\#(filler)]}"#)
    let items = (0..<WidgetLimits.sourceItems).map { _ in WidgetNode.Item(title: "t", detail: nil) }
    let (filled, _) = await tree.filled(at: at) { _ in SourceReading(items: items, total: 5_000) }
    let parts = filled.nodes.reduce(0) { $0 + 1 + ($1.items?.count ?? 0) }
    #expect(parts <= WidgetLimits.nodes)
    #expect(filled.sources.allSatisfy { $0.asOf == at && ($0.more ?? 0) >= 4_980 })
    let heavy = SourceReading(items: [.init(title: String(repeating: "x", count: 9_000), detail: nil)], total: 1)
    let big = await tree.filled(at: at) { _ in heavy }.tree
    #expect(try JSONEncoder().encode(big.root).count <= WidgetLimits.bytes)
}

@Test func laterTurnsAndTheModelSeeNoValuesButThePersonDoes() async {
    let tree = await card().filled(at: at) { _ in reading(2) }.tree
    let fallback = WidgetCard.fallback("", for: tree)
    #expect(fallback.contains("Next") && fallback.contains("[live calendar list]") && !fallback.contains("Event 0"))
    #expect(tree.text.contains("- Event 0: Today") && tree.text.contains("As of "))
}
