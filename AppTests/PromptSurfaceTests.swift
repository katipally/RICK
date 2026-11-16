@testable import Rick
import Foundation
import FoundationModels
import RModels
import XCTest

/// The system prompt, turn context and tools[] each fingerprint scenario sends, as text under AppTests/PromptSurface.
/// A change to any of them fails here with the changed lines until the snapshots are recorded again:
///   xcodebuild test ... -only-testing:RickAppTests/PromptSurfaceTests RICK_RECORD_PROMPT_SURFACE=1
@MainActor
final class PromptSurfaceTests: XCTestCase {
    private static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("PromptSurface", isDirectory: true)
    private static let diffLimit = 60

    func testThePromptSurfaceMatchesTheCommittedSnapshots() async throws {
        let (core, root) = try TurnKitTests.makeCore(appMapDefaults: [])
        defer { try? FileManager.default.removeItem(at: root) }
        await core.refreshSkills()
        let recording = ProcessInfo.processInfo.environment["RICK_RECORD_PROMPT_SURFACE"] == "1"
        let fileManager = FileManager.default
        if recording { try fileManager.createDirectory(at: Self.directory, withIntermediateDirectories: true) }

        var names: Set<String> = []
        for scenario in TurnKitTests.fingerprintScenarios {
            let (kit, sent) = await TurnKitTests.fingerprintTurn(scenario, core: core)
            defer { kit.computer.finish() }
            let name = Self.fileName(scenario.words, scenario.window)
            XCTAssertTrue(names.insert(name).inserted, "two scenarios render to \(name)")
            let rendered = try Self.render(scenario.words, scenario.window, kit: kit, context: sent)
            let url = Self.directory.appendingPathComponent(name)
            if recording { try rendered.write(to: url, atomically: true, encoding: .utf8); continue }
            guard let committed = try? String(contentsOf: url, encoding: .utf8) else {
                XCTFail("No snapshot for \(scenario.words) @ \(scenario.window). Record it: \(Self.rerecord)")
                continue
            }
            if committed != rendered {
                XCTFail("The prompt surface changed for \(scenario.words) @ \(scenario.window).\n\(Self.diff(name, committed, rendered))\nIf intended: \(Self.rerecord)")
            }
        }

        let stale = ((try? fileManager.contentsOfDirectory(atPath: Self.directory.path)) ?? []).filter { $0.hasSuffix(".txt") && !names.contains($0) }
        if recording { for name in stale { try fileManager.removeItem(at: Self.directory.appendingPathComponent(name)) } }
        else { XCTAssertTrue(stale.isEmpty, "Snapshots with no scenario: \(stale.sorted().joined(separator: ", ")). \(Self.rerecord)") }
    }

    private static let rerecord = "re-run with RICK_RECORD_PROMPT_SURFACE=1 (xcodebuild test ... RICK_RECORD_PROMPT_SURFACE=1) and review the fixture diff."

    private static func fileName(_ words: String, _ window: Int) -> String {
        let slug = words.lowercased().split { !$0.isASCII || !($0.isLetter || $0.isNumber) }.joined(separator: "-")
        return "\(slug)-\(window).txt"
    }

    /// Tools in the order the model gets them, each with its description and a one-line schema; the encoder sorts keys so the line is stable.
    private static func render(_ words: String, _ window: Int, kit: TurnKit, context: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let tools = try kit.tools.map { tool in
            "### \(tool.name)\n\(tool.description)\nschema: \(String(decoding: try encoder.encode(tool.parameters), as: UTF8.self))"
        }
        return ["# \(words) @ \(window) tokens", "## system", kit.request.system, "## turn context", context, "## tools (\(kit.tools.count)): \(kit.tools.map(\.name).joined(separator: ", "))"].joined(separator: "\n") + "\n" + tools.joined(separator: "\n") + "\n"
    }

    /// Changed lines only, numbered in the committed file (-) and the rendered one (+); O(ND) through Swift's Myers diff.
    private static func diff(_ name: String, _ committed: String, _ rendered: String) -> String {
        let old = committed.components(separatedBy: "\n"), new = rendered.components(separatedBy: "\n")
        var changes: [(line: Int, text: String)] = []
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, let element, _): changes.append((offset * 2, "-\(offset + 1): \(element)"))
            case .insert(let offset, let element, _): changes.append((offset * 2 + 1, "+\(offset + 1): \(element)"))
            }
        }
        let lines = changes.sorted { $0.line < $1.line }.map(\.text)
        let shown = lines.prefix(diffLimit) + (lines.count > diffLimit ? ["... \(lines.count - diffLimit) more changed lines"] : [])
        return (["--- PromptSurface/\(name) (committed)", "+++ PromptSurface/\(name) (rendered)"] + shown).joined(separator: "\n")
    }
}
