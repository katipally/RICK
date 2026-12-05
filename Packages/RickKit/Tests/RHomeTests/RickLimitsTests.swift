import Foundation
import Testing
@testable import RHome

@Test func contextSharesScaleWithTheWindow() {
    let window = RickLimits.Context.defaultWindow
    #expect(window == 8_192)
    #expect(RickLimits.Context.results(window: window) == 3_584)
    #expect(RickLimits.Context.mentions(window: window) == 7_168)
    #expect(RickLimits.Context.replyCeiling(window: window) == 2_048)
    #expect(RickLimits.Context.appToolOutput(window: window) == 2_000)
    #expect(RickLimits.Context.appToolOutput(window: 4_000) == 1_000)
    #expect(RickLimits.Context.results(window: 0) == 0)
}

@Test func tokenSharesLeaveRoomForThePromptAndEachConversionUndoesTheOther() {
    for window in [1_000, 8_192, 200_000, 1_000_000] {
        #expect(RickLimits.Context.replyCeiling(window: window) < window)
    }
    #expect(RickLimits.Tokens.charactersPerToken > 0)
    #expect(RickLimits.Tokens.tokens(characters: RickLimits.Tokens.characters(tokens: 1_234)) == 1_234)
}

@Test func memoryLimitsShareTheTokenRatio() {
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 8_192) == Int(RickLimits.Tokens.characters(tokens: 8_192 * 0.06)))
    #expect(MemoryStore.recallCharacters(contextTokens: 8_192) == Int(RickLimits.Tokens.characters(tokens: 8_192 * 0.03)))
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 10_000_000) == MemoryStore.alwaysOnCeiling)
    #expect(MemoryStore.alwaysOnLimit(windowTokens: -5) == 0)
}

/// Source files under `root` that spell the token ratio as a literal instead of using `RickLimits.Tokens`.
private func tokenRatioLiterals(under root: URL) throws -> [String] {
    var found: [String] = []
    for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" && file.lastPathComponent != "RickLimits.swift" {
        for (number, line) in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).enumerated() where line.contains(#/[/*]\s*3\.5\b/#) {
            found.append("\(file.lastPathComponent):\(number + 1)")
        }
    }
    return found
}

@Test func theRatioScannerFindsLiteralsAndSkipsRickLimits() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-scan-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "let a = x / 3.5\nlet b = x * 3.5\nlet c = \"gemini-3.5-flash\"\n".write(to: folder.appendingPathComponent("Bad.swift"), atomically: true, encoding: .utf8)
    try "let a = x / 3.5\n".write(to: folder.appendingPathComponent("RickLimits.swift"), atomically: true, encoding: .utf8)
    #expect(try tokenRatioLiterals(under: folder) == ["Bad.swift:1", "Bad.swift:2"])
}

@Test
func noSourceOutsideRickLimitsSpellsTheTokenRatio() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
    #expect(try tokenRatioLiterals(under: sources).isEmpty)
}

@Test func openPanelNeverTakesMoreThanHalfTheDisplay() {
    #expect(RickLimits.Panel.maxScreenShare == 0.5)
}
