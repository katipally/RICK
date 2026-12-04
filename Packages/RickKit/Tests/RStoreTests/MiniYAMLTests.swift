import RChat
import Testing
@testable import RStore

@Test func miniYAMLReadsMapsListsFlowAndBlockText() throws {
    let document = try MiniYAML.parse("""
        name: Morning
        list:
          - a
          - b: 1
            c: two
        flow: {x: 1, y: [1, 2]}
        note: |
          line one
          line two
        """)
    guard case .object(let map) = document.value else { Issue.record("not a map"); return }
    #expect(map["name"] == .string("Morning"))
    #expect(map["list"] == .array([.string("a"), .object(["b": .number(1), "c": .string("two")])]))
    #expect(map["flow"] == .object(["x": .number(1), "y": .array([.number(1), .number(2)])]))
    #expect(map["note"]?.string?.hasPrefix("line one\nline two") == true)
    #expect(document.lines["list"] == 2)
}

@Test func miniYAMLReportsTheLineOfEveryRefusal() {
    let cases: [(String, Int)] = [
        ("a: 1\nb:\n\t- x", 3),
        ("a: 1\nb: 2\na: 3", 3),
        ("a: &anchor 1", 1),
        ("a: *alias", 1),
        ("a: !tag 1", 1),
        ("a:\n   b: 1", 2),
        ("a: [1, 2", 1),
        ("a: 1\n---\nb: 2", 2),
    ]
    for (text, line) in cases {
        do { _ = try MiniYAML.parse(text); Issue.record("accepted: \(text)") }
        catch let failure as MiniYAML.Failure { #expect(failure.line == line, "\(text)") }
        catch { Issue.record("wrong error for \(text)") }
    }
}

@Test func miniYAMLNumbersLinesFromTheGivenFirstLine() {
    do { _ = try MiniYAML.parse("a: 1\na: 2", firstLine: 10); Issue.record("accepted") }
    catch let failure as MiniYAML.Failure { #expect(failure.line == 11) }
    catch { Issue.record("wrong error") }
}

@Test func miniYAMLTakesEmptyTextAndKeepsQuotedLookalikes() throws {
    _ = try MiniYAML.parse("")
    let document = try MiniYAML.parse("a: \"1\"\nb: 'true'\nc: \"x\\ny\"")
    guard case .object(let map) = document.value else { Issue.record("not a map"); return }
    #expect(map["a"] == .string("1") && map["b"] == .string("true") && map["c"] == .string("x\ny"))
}

@Test func miniYAMLReadsAThousandsOfKeysInOnePass() throws {
    let text = (0..<5_000).map { "key\($0): value\($0)" }.joined(separator: "\n")
    guard case .object(let map) = try MiniYAML.parse(text).value else { Issue.record("not a map"); return }
    #expect(map.count == 5_000)
}

@Test func miniYAMLRefusesNestingPastItsLimit() {
    var text = ""
    for depth in 0..<40 { text += String(repeating: "  ", count: depth) + "k\(depth):\n" }
    #expect(throws: MiniYAML.Failure.self) { _ = try MiniYAML.parse(text) }
}
