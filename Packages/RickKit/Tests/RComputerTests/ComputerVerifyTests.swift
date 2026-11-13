import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

private func element(_ role: String, _ label: String, index: Int? = nil, value: String? = nil, enabled: Bool? = nil, extra: [String: JSONValue] = [:]) -> JSONValue {
    var fields: [String: JSONValue] = ["role": .string(role), "label": .string(label)]
    if let index { fields["element_index"] = .int(index) } else { fields["display_only"] = .bool(true) }
    if let value { fields["value"] = .string(value) }
    if let enabled { fields["enabled"] = .bool(enabled) }
    return .object(fields.merging(extra) { _, new in new })
}

private func observation(_ elements: [JSONValue]?, window: Bool = true, trusted: Bool = true, complete: Bool = false) -> StateObservation {
    let bounds: JSONValue = .object(["x": .number(10), "y": .number(20), "width": .number(400), "height": .number(300)])
    return StateObservation(window: window ? .object(["window_id": .int(1), "bounds": bounds]) : nil, elements: elements, trusted: trusted, complete: complete)
}

private func predicate(label: String? = nil, role: String? = nil, _ fields: [String: JSONValue] = [:]) -> JSONValue {
    var selector: [String: JSONValue] = [:]
    if let label { selector["label_contains"] = .string(label) }
    if let role { selector["role"] = .string(role) }
    return .object(["element": .object(fields.merging(["selector": .object(selector)]) { _, new in new })])
}

private func status(_ expect: JSONValue, _ seen: StateObservation) -> (PredicateStatus, UnknownReason?) {
    let outcome = StateVerifier.evaluate([expect], seen)[0]
    return (outcome.status, outcome.reason)
}

@Test func anElementWithTheExpectedValueSatisfies() {
    let seen = observation([element("AXTextField", "Name", index: 0, value: "Rick")])
    #expect(status(predicate(label: "name", ["value_equals": .string("Rick")]), seen).0 == .satisfied)
    #expect(status(predicate(label: "name", ["value_equals": .string("Morty")]), seen).0 == .unsatisfied)
}

@Test func theButtonRoleAnswersToItsAccessibilityName() {
    let seen = observation([element("AXPushButton", "Save", index: 0)])
    #expect(status(predicate(label: "Save", role: "button", ["exists": .bool(true)]), seen).0 == .satisfied)
    #expect(status(predicate(label: "Save", role: "AXButton"), seen).0 == .satisfied)
}

@Test func absenceInAPartialTreeIsUnknownNeverUnsatisfied() {
    let seen = observation([element("AXButton", "Other", index: 0)])
    #expect(status(predicate(label: "Save", ["exists": .bool(true)]), seen) == (.unknown, .observationUnavailable))
    #expect(status(predicate(label: "Save", ["exists": .bool(true)]), observation([element("AXButton", "Other", index: 0)], complete: true)).0 == .unsatisfied)
}

@Test func aControlBeatsItsDisplayOnlyCaption() {
    let seen = observation([element("AXStaticText", "Volume", value: "3"), element("AXSlider", "Volume", index: 0, value: "8")])
    #expect(status(predicate(label: "Volume", ["value_equals": .string("8")]), seen).0 == .satisfied)
}

@Test func twoMatchesMakeAValueCheckAmbiguousButNotAnExistenceCheck() {
    let seen = observation([element("AXButton", "Item", index: 0, value: "1"), element("AXButton", "Item 2", index: 1, value: "1")])
    #expect(status(predicate(label: "item", ["value_equals": .string("1")]), seen) == (.unknown, .multiMatch))
    #expect(status(predicate(label: "item", ["exists": .bool(true)]), seen).0 == .satisfied)
}

@Test func pageContentIsNeverVouchedFor() {
    let web = element("AXWebArea", "Page", index: 0)
    let inside = element("AXButton", "Buy", index: 1, extra: ["parent_index": .int(0)])
    #expect(status(predicate(label: "Buy", ["exists": .bool(true)]), observation([web, inside])) == (.unknown, .untrustedSource))
    let marked = element("AXButton", "Buy", index: 0, extra: ["in_web_content": .bool(true)])
    #expect(status(predicate(label: "Buy", ["exists": .bool(true)]), observation([marked])) == (.unknown, .untrustedSource))
}

@Test func anUntrustedOrMissingReadIsUnknownWithItsReason() {
    #expect(status(predicate(label: "x"), observation([], trusted: false)) == (.unknown, .untrustedSource))
    #expect(status(predicate(label: "x"), observation(nil)) == (.unknown, .observationUnavailable))
    #expect(status(predicate(label: "x"), observation([], window: false)) == (.unknown, .targetMissing))
}

@Test func aValueTheElementDoesNotReportIsUnsupportedNotFalse() {
    let seen = observation([element("AXButton", "Go", index: 0)])
    #expect(status(predicate(label: "Go", ["selected": .bool(true)]), seen) == (.unknown, .unsupportedPredicate))
}

@Test func windowExistenceAndBoundsUseTheToleranceGiven() {
    let exists: JSONValue = .object(["window": .object(["exists": .bool(true)])])
    #expect(status(exists, observation(nil)).0 == .satisfied)
    #expect(status(exists, observation(nil, window: false)).0 == .unsatisfied)
    func bounds(_ width: Double, tolerance: Double? = nil) -> JSONValue {
        var box: [String: JSONValue] = ["x": .number(10), "y": .number(20), "width": .number(width), "height": .number(300)]
        if let tolerance { box["tolerance_px"] = .number(tolerance) }
        return .object(["window": .object(["bounds": .object(box)])])
    }
    #expect(status(bounds(400), observation(nil)).0 == .satisfied)
    #expect(status(bounds(401), observation(nil)).0 == .satisfied)
    #expect(status(bounds(405), observation(nil)).0 == .unsatisfied)
    #expect(status(bounds(405, tolerance: 6), observation(nil)).0 == .satisfied)
}

@Test func aPredicateWithBothOrNeitherKindIsInvalid() {
    #expect(status(.object([:]), observation(nil)) == (.unknown, .invalidPredicate))
    #expect(StateVerifier.invalidPredicate([predicate(label: " ")]) != nil)
    #expect(StateVerifier.invalidPredicate([predicate(label: "x", ["exists": .bool(false)])]) != nil)
    #expect(StateVerifier.invalidPredicate([predicate(label: "x")]) == nil)
}

@Test func theWorstOutcomeDecidesTheStatus() {
    func outcome(_ status: PredicateStatus) -> PredicateOutcome { PredicateOutcome(index: 0, status: status, reason: nil, observed: nil) }
    #expect(PredicateOutcome.aggregate([outcome(.satisfied), outcome(.unknown)]) == .unknown)
    #expect(PredicateOutcome.aggregate([outcome(.unknown), outcome(.unsatisfied)]) == .unsatisfied)
    #expect(PredicateOutcome.aggregate([outcome(.satisfied)]) == .satisfied)
}

private func verifier(_ elements: [FakeComputerElement]) -> RickComputerDriver {
    let window = FakeComputerElement("AXWindow", "Main", window: 7, elements)
    var host = ComputerHost()
    host.windows = { [WindowRecord(windowID: 7, pid: 50, appName: "Fake", title: "Main", bounds: CGRect(x: 0, y: 0, width: 100, height: 100), layer: 0, zIndex: 1, isOnScreen: true)] }
    return RickComputerDriver(ax: FakeComputerAX(apps: [50: FakeComputerElement("AXApplication", "", [window])]), host: host)
}

private func verify(_ driver: RickComputerDriver, _ extra: [String: JSONValue]) async throws -> JSONValue {
    var args: [String: JSONValue] = ["pid": .number(50), "window_id": .number(7), "session": .string("v")]
    args.merge(extra) { _, new in new }
    return try await driver.call("verify_state", args)
}

@Test func verifyStateReportsAHeldExpectationAsVerified() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "Rick", actions: ["AXConfirm"])
    let expect: JSONValue = .array([.object(["element": .object(["selector": .object(["label_contains": .string("Name")]), "value_equals": .string("Rick")])])])
    let reply = try await verify(verifier([field]), ["expect": expect, "timeout_ms": .number(0)])
    let report = ActionReport(reply)
    #expect(report.outcome == .sent && report.verified == "true")
    #expect(reply["structuredContent"]?["stable"] == .bool(true) && reply["structuredContent"]?["samples"]?.integer == 1)
}

@Test func aStateThatNeverHoldsIsReportedUnsatisfiedAfterItsTimeout() async throws {
    let field = FakeComputerElement("AXTextField", "Name", value: "Morty", actions: ["AXConfirm"])
    let expect: JSONValue = .array([.object(["element": .object(["selector": .object(["label_contains": .string("Name")]), "value_equals": .string("Rick")])])])
    let reply = try await verify(verifier([field]), ["expect": expect, "timeout_ms": .number(1500)])
    #expect(reply["structuredContent"]?["status"]?.string == "unsatisfied" && ActionReport(reply).verified == "false")
    #expect((reply["structuredContent"]?["samples"]?.integer ?? 0) >= 2)
}

@Test func aZeroTimeoutTakesOneSampleAndRefusesMoreStableSamples() async throws {
    let expect: JSONValue = .array([.object(["window": .object(["exists": .bool(true)])])])
    let reply = try await verify(verifier([]), ["expect": expect, "timeout_ms": .number(0)])
    #expect(reply["structuredContent"]?["status"]?.string == "satisfied")
    let refused = try await verify(verifier([]), ["expect": expect, "timeout_ms": .number(0), "stable_samples": .number(3)])
    #expect(refused["isError"] == .bool(true))
}

@Test func verifyLimitsAreEnforced() async throws {
    let one: JSONValue = .object(["window": .object(["exists": .bool(true)])])
    #expect(try await verify(verifier([]), ["expect": .array([])])["isError"] == .bool(true))
    #expect(try await verify(verifier([]), ["expect": .array(Array(repeating: one, count: 9))])["isError"] == .bool(true))
    #expect(try await verify(verifier([]), ["expect": .array([one]), "timeout_ms": .number(20_000)])["isError"] == .bool(true))
}

@Test func boldAndItalicAreCheckedAgainstTheFontAttributesAndAMixedTextIsUnknown() {
    let heavy = element("AXTextArea", "Body", index: 0, extra: ["bold": .bool(true), "italic": .bool(false)])
    #expect(status(predicate(role: "AXTextArea", ["bold": .bool(true)]), observation([heavy])).0 == .satisfied)
    #expect(status(predicate(role: "AXTextArea", ["bold": .bool(true), "italic": .bool(false)]), observation([heavy])).0 == .satisfied)
    #expect(status(predicate(role: "AXTextArea", ["bold": .bool(false)]), observation([heavy])).0 == .unsatisfied)
    #expect(status(predicate(role: "AXTextArea", ["italic": .bool(true)]), observation([heavy])).0 == .unsatisfied)
    let mixed = element("AXTextArea", "Body", index: 0)
    #expect(status(predicate(role: "AXTextArea", ["bold": .bool(true)]), observation([mixed])) == (.unknown, .unsupportedPredicate), "no uniform font to compare")
}

@Test func theDriverVerifiesBoldFromTheTextAreasOwnAttributes() async throws {
    func area(_ font: String) -> FakeComputerElement {
        let area = FakeComputerElement("AXTextArea", "Body", value: "Rick test line")
        area.setSettable([kAXValueAttribute])
        area.setText(selection: NSRange(location: 0, length: 14), fonts: [FontRun(font: font, size: 12, length: 14)])
        return area
    }
    func expect(bold: Bool) -> JSONValue { .array([.object(["element": .object(["selector": .object(["role": .string("AXTextArea")]), "bold": .bool(bold)])])]) }
    let heavy = ActionReport(try await verify(verifier([area("Helvetica-Bold")]), ["expect": expect(bold: true), "timeout_ms": .number(0)]))
    #expect(heavy.verified == "true")
    let light = ActionReport(try await verify(verifier([area("Helvetica")]), ["expect": expect(bold: true), "timeout_ms": .number(0)]))
    #expect(light.verified == "false", "regular Helvetica is not bold, however the text looks")
}
