import Foundation
import Testing
@testable import RChat
@testable import RComputer

private func assertion(_ attribute: String = "name", expected: String = "Report saved") -> WindowDOMVerificationArguments {
    .init(targetID: "target-1", tabID: "tab-1", expectedURL: "https://fixture.test/done", attribute: attribute,
          name: "Report saved", role: "status", expected: expected)
}
private func contentRow(ref: String = "p2:0", name: String = "Report saved", role: String = "status", visibility: String = "in_viewport", states: JSONValue = .object([:])) -> JSONValue {
    .object(["ref": .string(ref), "name": .string(name), "role": .string(role), "visibility": .string(visibility), "states": states])
}
private func snapshot(complete: Bool = true, tab: String = "tab-1", url: String = "https://fixture.test/done", content: [JSONValue] = [contentRow()], actions: [JSONValue] = []) -> JSONValue {
    .object(["target_id": .string("target-1"), "tab_id": .string(tab),
        "snapshot": .object(["id": .string("p2"), "format": .string("semantic_v2"), "complete": .bool(complete)]),
        "page": .object(["url": .string(url), "title": .string("Fixture complete")]), "refs": .array(actions), "content_refs": .array(content)])
}

@Test func windowDOMReadsContentRowsAndChecksLiteralPageOrCheckboxState() throws {
    let proof = try WindowDOMStateReader.read(assertion(), response: snapshot(), bundleID: "com.fixture")
    #expect(proof.satisfied && proof.source == "window_dom")
    #expect(proof.actual == "Report saved")
    #expect(try !WindowDOMStateReader.read(assertion(expected: "report saved"), response: snapshot(), bundleID: "com.fixture").satisfied)
    #expect(try WindowDOMStateReader.read(assertion("title", expected: "Fixture complete"), response: snapshot(), bundleID: "com.fixture").satisfied)
    #expect(try WindowDOMStateReader.read(assertion("url", expected: "https://fixture.test/done"), response: snapshot(), bundleID: "com.fixture").satisfied)
    var args = assertion("checked", expected: "true"); args.role = "checkbox"
    let checked = snapshot(content: [], actions: [contentRow(role: "checkbox", states: .object(["checked": .bool(true)]))])
    #expect(try WindowDOMStateReader.read(args, response: checked, bundleID: "com.fixture").satisfied)
    args.expected = "false"
    #expect(try !WindowDOMStateReader.read(args, response: checked, bundleID: "com.fixture").satisfied)
}

@Test func windowDOMProofRefusesPartialWrongPageDuplicateHiddenAndCredentialEvidence() {
    let badSnapshots = [snapshot(complete: false), snapshot(tab: "other-tab"), snapshot(url: "https://other.test/done"),
        snapshot(content: [contentRow(), contentRow(ref: "p2:1")]),
        snapshot(content: [contentRow(), contentRow()]), snapshot(content: [contentRow(ref: "p1:0")]),
        snapshot(content: [contentRow(visibility: "offscreen")]),
        snapshot(content: [contentRow(states: .object(["protected": .bool(true)]))])]
    for response in badSnapshots {
        #expect(throws: SoftFailure.self) { try WindowDOMStateReader.read(assertion(), response: response, bundleID: "com.fixture") }
    }
    var args = assertion(); args.name = "Account password"
    #expect(throws: SoftFailure.self) { try WindowDOMStateReader.read(args, response: snapshot(content: [contentRow(name: args.name)]), bundleID: "com.fixture") }
    args = assertion("absent")
    #expect(throws: SoftFailure.self) { try WindowDOMStateReader.read(args, response: snapshot(), bundleID: "com.fixture") }
    args = assertion("value")
    #expect(throws: SoftFailure.self) { try WindowDOMStateReader.read(args, response: snapshot(), bundleID: "com.fixture") }
    args = assertion(); args.expectedURL = "https://user:password@fixture.test/done"
    #expect(throws: SoftFailure.self) { try WindowDOMStateReader.read(args, response: snapshot(), bundleID: "com.fixture") }
}
