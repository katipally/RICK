import Foundation
import os
import Testing
@testable import RHome

private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("rick-core-\(UUID().uuidString)", isDirectory: true) }

private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// One minute later on every read, so each fact is newer than the one before.
private func store(_ directory: URL) -> MemoryStore {
    let ticks = OSAllocatedUnfairLock(initialState: 0)
    return MemoryStore(directory: directory, now: { start.addingTimeInterval(Double(ticks.withLock { $0 += 1; return $0 }) * 60) }, embedder: nil)
}

@Test func whatIsAlwaysInMindRanksPinnedThenPeopleThenPlansThenPreferencesThenTheRestNewestFirst() async throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = store(directory)
    try await memory.remember("The user likes jazz.", source: "q")
    try await memory.remember("The user prefers short replies.", source: "q", kind: .preference)
    try await memory.remember("The user flies to Oslo.", source: "q", kind: .plan, until: "2999-01-01")
    try await memory.remember("The user's sister is Mia.", source: "q")
    try await memory.remember("The user drinks tea.", source: "q")
    try await memory.remember("The user may like golf.", source: "q", status: .tentative)
    let guessed = try await memory.remember("The user rides a red bike.", source: "q", kind: .possession, status: .learned)
    #expect(await memory.core(instructions: "", limit: 10_000).facts.map(\.text).contains("The user rides a red bike.") == false, "a learned fact waits for a pin or a Yes")
    try await memory.pin(id: guessed.id, true)
    let core = await memory.core(instructions: "", limit: 10_000)
    #expect(core.facts.map(\.text) == ["The user rides a red bike.", "The user's sister is Mia.", "The user flies to Oslo.", "The user prefers short replies.", "The user drinks tea.", "The user likes jazz."])
    #expect(core.movedOut.isEmpty)
    #expect(await store(directory).fact(id: guessed.id)?.pinned == true, "the pin is in the file")
}

@Test func theFactsTakeAtMostSixThousandCharactersAndWhatMovesOutIsJournaledOnce() async throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = store(directory)
    for index in 0..<40 { try await memory.remember("Fact \(index) " + String(repeating: "y", count: 190), source: "q") }
    let core = await memory.core(instructions: "", limit: MemoryStore.alwaysOnCeiling)
    #expect(core.facts.reduce(0) { $0 + $1.labeled.count + 3 } <= MemoryStore.factsCeiling)
    #expect(core.used <= core.limit && !core.movedOut.isEmpty && core.facts.count + core.movedOut.count == 40)
    let moves = { await memory.journal().filter { $0.operation == "move_out" } }
    #expect(Set(await moves().map(\.factID)) == Set(core.movedOut.map(\.id)))
    _ = await memory.core(instructions: "", limit: MemoryStore.alwaysOnCeiling)
    #expect(await moves().count == core.movedOut.count, "a fact still out is not journaled again")
    try await memory.pin(id: core.movedOut[0].id, true)
    #expect(await memory.core(instructions: "", limit: MemoryStore.alwaysOnCeiling).facts.first?.id == core.movedOut[0].id, "a pin brings it back in, first")
}

@Test func aSmallWindowKeepsFewerFactsWithinItsLimitAndTheOwnersWordsComeFirst() async throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = store(directory)
    try await memory.updateProfile("Name: Sam")
    for index in 0..<30 { try await memory.remember("The user keeps note \(index) about the garden shed.", source: "q") }
    let small = await memory.core(instructions: "Answer briefly.", limit: MemoryStore.alwaysOnLimit(windowTokens: 4_096))
    let large = await memory.core(instructions: "Answer briefly.", limit: MemoryStore.alwaysOnLimit(windowTokens: 200_000))
    #expect(small.used <= small.limit && small.facts.count < large.facts.count)
    #expect(small.aboutYou == "Name: Sam")
    #expect(small.howRickWorks == "Answer briefly.")
}

@Test func theAlwaysOnLimitIsSixPercentOfTheWindowUpToTenThousand() {
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 8_192) == Int(RickLimits.Tokens.characters(tokens: 8_192 * 0.06)))
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 4_096) < MemoryStore.alwaysOnLimit(windowTokens: 32_000))
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 1_000_000) == MemoryStore.alwaysOnCeiling)
    #expect(MemoryStore.alwaysOnLimit(windowTokens: 0) == 0 && MemoryStore.alwaysOnLimit(windowTokens: -5) == 0)
}

@Test func olderStatusWordsReadAsTheNewOnes() async throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (id, key) in [("seen", "status: observed\n"), ("said", "status: stated\n"), ("bare", ""), ("new", "status: learned\n")] {
        try "---\ncreated: 2026-11-01T12:00:00Z\nsource: \"q\"\norigin: chat\n\(key)---\nThe user likes \(id).\n".write(to: directory.appendingPathComponent("\(id).md"), atomically: true, encoding: .utf8)
    }
    let memory = store(directory)
    #expect(await memory.fact(id: "seen")?.status == .learned)
    #expect(await memory.fact(id: "said")?.status == .confirmed)
    #expect(await memory.fact(id: "bare")?.status == .confirmed)
    #expect(await memory.fact(id: "new")?.status == .learned)
}

@Test func aForgottenFactLeavesAHiddenTombstoneThatUndoRestoresAndLintRemovesAfterNinetyDays() async throws {
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = store(directory)
    let fact = try await memory.remember("The user's cat is named Pixel.", source: "q")
    try await memory.forget(id: fact.id, reason: "You asked to forget it.", device: "Mac")
    let file = directory.appendingPathComponent("\(fact.id).md")
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.contains("forgotten: ") && text.contains("forgotten_by: \"Mac\"") && text.contains("forgotten_reason: \"You asked to forget it.\"") && text.hasSuffix("---\n"))
    let (listed, found) = (await memory.list(), await memory.find("Pixel"))
    #expect(await memory.fact(id: fact.id) == nil && listed.isEmpty && found.isEmpty)
    #expect(await memory.core(instructions: "", limit: 10_000).facts.isEmpty)
    let entry = try #require(await memory.lastChange(of: fact.id))
    try await memory.undo(entry.id)
    #expect(await memory.fact(id: fact.id)?.text == fact.text)
    try await memory.forget(id: fact.id)
    _ = await memory.lint(now: start.addingTimeInterval(30 * 86_400))
    #expect(FileManager.default.fileExists(atPath: file.path), "kept while another device may still need the forget")
    _ = await memory.lint(now: start.addingTimeInterval(100 * 86_400))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func theSourceBadgeSaysWhoWroteIt() {
    let base = MemoryFact(id: "a", text: "x", source: "q", created: start, origin: "chat")
    var settings = base, tool = base, quoted = base, learned = base, hand = base
    settings.writer = MemoryWriter(path: .settings)
    tool.writer = MemoryWriter(path: .tool)
    quoted.writer = MemoryWriter(path: .tool, messageID: "m1")
    learned.writer = MemoryWriter(path: .reflect, messageID: "m1")
    hand.origin = ""
    #expect([settings.provenance, tool.provenance, quoted.provenance, learned.provenance, hand.provenance] == [.you, .outside, .learned, .learned, .you])
}

@Test func aPersonalDetailNeedsNoYesButStaysOutOfMindUnlessPinned() async throws {
    #expect(MemorySuggestions.isSensitive("The user lives in Austin.") && !MemorySuggestions.asksFirst("The user lives in Austin."))
    #expect(MemorySuggestions.asksFirst("The user takes medication for anxiety.") && MemorySuggestions.isSensitive("The user takes medication for anxiety."))
    let directory = folder()
    defer { try? FileManager.default.removeItem(at: directory) }
    let memory = store(directory)
    let home = try await memory.remember("The user lives in Austin.", source: "q")
    #expect(await memory.core(instructions: "", limit: 10_000).facts.isEmpty)
    try await memory.pin(id: home.id, true)
    #expect(await memory.core(instructions: "", limit: 10_000).facts.map(\.id) == [home.id])
}
