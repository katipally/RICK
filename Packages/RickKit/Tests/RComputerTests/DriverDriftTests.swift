import Foundation
import Testing
@testable import RChat
@testable import RComputer

/// The gate mirrors by hand how the Rust driver names steps and keys, and three bypasses came from the two drifting apart. These read the Rust source as text
/// and fail when it names a step alias or a key the Swift tables do not fold the same way.
private let driver = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Driver/crates")

private func rust(_ file: String) throws -> String { try String(contentsOf: driver.appendingPathComponent(file), encoding: .utf8) }

/// The text of `source` from the first `start` to the first `end` after it.
private func block(_ source: String, from start: String, to end: String) throws -> Substring {
    let head = try #require(source.range(of: start), "\(start) is gone from the driver")
    let tail = try #require(source.range(of: end, range: head.upperBound..<source.endIndex), "\(start) no longer ends with \(end)")
    return source[head.upperBound..<tail.lowerBound]
}

/// The quoted names of a match arm such as `"a" | "b" =>`.
private func names(_ arm: Substring) -> [String] { arm.matches(of: /"((?:[^"\\]|\\.)*)"/).map { String($0.output.1).replacingOccurrences(of: "\\\\", with: "\\") } }

private func arms(_ body: Substring) -> [(names: [String], value: String)] {
    body.matches(of: /((?:"(?:[^"\\]|\\.)*"\s*\|\s*)*"(?:[^"\\]|\\.)*")\s*=>\s*(?:\{\s*)?(?:flags\s*\|=\s*CGEventFlags::)?"?(\w+)"?/).map { (names($0.output.1), String($0.output.2)) }
}

@Test func everyStepAliasAndKeyStepOfTheDriverIsOneTheGateReadsTheSameWay() throws {
    let batch = try rust("cua-driver-core/src/batch_tools.rs")
    let aliases = try block(batch, from: "const TOOL_ALIASES: &[(&str, &str)] = &[", to: "];").matches(of: /\(\s*"(\w+)"\s*,\s*"(\w+)"\s*\)/).map { (String($0.output.1), String($0.output.2)) }
    #expect(aliases.count >= 7, "TOOL_ALIASES was read")
    for (name, tool) in aliases { #expect(DriverToolNames.stepAliases[name] == tool, "the driver runs a `\(name)` step as \(tool)") }
    let keySteps = names(try block(batch, from: "const KEY_TOOL_NAMES: &[&str] = &[", to: "];"))
    #expect(Set(keySteps) == DriverToolNames.keySteps, "KEY_TOOL_NAMES and keySteps differ: \(Set(keySteps).symmetricDifference(DriverToolNames.keySteps).sorted())")
}

@MainActor @Test func everyKeyNameTheDriverTakesForAKeyTheGateJudgesFoldsToTheSameKey() throws {
    let keyboard = try rust("platform-macos/src/input/keyboard.rs")
    let folded = arms(try block(keyboard, from: "fn canonical_key_name(key: &str) -> String {", to: ".to_owned()"))
    let codes = arms(try block(keyboard, from: "pub(super) fn key_name_to_code(key: &str) -> anyhow::Result<u16> {", to: "_ => anyhow::bail!"))
    let flags = arms(try block(keyboard, from: "fn modifier_flags(modifiers: &[&str]) -> CGEventFlags {", to: "_ => {}"))
    #expect(folded.count >= 8 && codes.count >= 60 && flags.count == 5, "the driver's key tables were read")
    let alias = Dictionary(folded.flatMap { arm in arm.names.map { ($0, arm.value) } }, uniquingKeysWith: { first, _ in first })
    let code = Dictionary(codes.flatMap { arm in arm.names.map { ($0, arm.value) } }, uniquingKeysWith: { first, _ in first })
    /// `canonical_key_name`, then `key_name_to_code`.
    func driverCode(_ name: String) -> String? {
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        let compact = lower.count < 2 ? lower : lower.filter { !" _-".contains($0) }
        return code[alias[compact] ?? compact]
    }
    // The keys whose press the gate judges, by the driver's key code, and what the gate calls each.
    let judged: [String: Set<String>] = ["36": ["RETURN"], "48": ["TAB"], "49": ["SPACE"], "51": ["DELETE", "BACKSPACE"], "117": ["FORWARDDELETE"], "123": ["LEFT"], "124": ["RIGHT"], "125": ["DOWN"], "126": ["UP"],
                                         "55": ["CMD"], "56": ["SHIFT"], "58": ["OPT"], "59": ["CTRL"], "63": ["FN"]]
    for name in Set(alias.keys).union(alias.values).union(code.keys) {
        guard let pressed = driverCode(name), let wanted = judged[pressed] else { continue }
        let gate = DriverTurnGate.chordKeys(name)
        #expect(gate.count == 1 && gate.isSubset(of: wanted), "the driver presses key \(pressed) for \"\(name)\", which the gate reads as \(gate.sorted())")
    }
    let modifier: [String: String] = ["CGEventFlagCommand": "CMD", "CGEventFlagShift": "SHIFT", "CGEventFlagAlternate": "OPT", "CGEventFlagControl": "CTRL", "CGEventFlagSecondaryFn": "FN"]
    for arm in flags {
        let wanted = try #require(modifier[arm.value], "a modifier flag the gate does not know: \(arm.value)")
        for name in arm.names { #expect(DriverTurnGate.chordKeys(name) == [wanted] && DriverTurnGate.modifierKeys.contains(wanted), "press_key holds \(wanted) for \"\(name)\"") }
    }
}
