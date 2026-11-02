import Foundation
import os
import Testing
@testable import RHome

private func tempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("rick-memory-\(UUID().uuidString)", isDirectory: true)
}

/// A clock that moves one minute per read, so recency is deterministic.
private func ticking() -> @Sendable () -> Date {
    let ticks = OSAllocatedUnfairLock(initialState: 0)
    return { Date(timeIntervalSince1970: 1_800_000_000 + Double(ticks.withLock { $0 += 1; return $0 }) * 60) }
}

private func store(_ directory: URL) -> MemoryStore { MemoryStore(directory: directory, now: ticking()) }

@Test func anEmptyOrMissingFolderYieldsNothingAndCreatesNothing() async throws {
    let folder = tempDirectory()
    let memory = store(folder)
    #expect(await memory.facts().isEmpty)
    #expect(await memory.find("anything").isEmpty)
    #expect(await memory.snapshot(matching: "cat", characters: 1_000) == "")
    #expect(await memory.journal().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test func rememberingCreatesTheFolderAndAReadableMarkdownFile() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = try await store(folder).remember("The user's boat is named Marigold.", source: "my boat is named \"Marigold\"")
    let text = try String(contentsOf: folder.appendingPathComponent(saved.id + ".md"), encoding: .utf8)
    #expect(text.hasPrefix("---\ncreated: 20"))
    #expect(text.contains(#"source: "my boat is named \"Marigold\"""#))
    #expect(text.hasSuffix("---\nThe user's boat is named Marigold.\n"))
    #expect(await store(folder).facts() == [saved])
}

@Test func factsAreOneLineAndTheQuoteIsKept() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = try await store(folder).remember("Line one\n---\n  line   two", source: "said\nso")
    #expect(saved.text == "Line one --- line two")
    #expect(saved.source == "said so")
    #expect(await store(folder).facts().first?.text == "Line one --- line two")
}

@Test func theSameFactIsRefreshedNotDuplicatedAndTheOldCopyIsJournaled() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let first = try await memory.remember("My cat is Pixel.", source: "my cat is Pixel")
    let second = try await memory.remember("  my cat is pixel ", source: "my cat is Pixel!")
    #expect(first.id == second.id)
    #expect(await memory.facts().count == 1)
    let journal = await memory.journal()
    #expect(journal.map(\.operation) == ["update", "remember"])
    #expect(journal[0].before?.contains("My cat is Pixel.") == true)
}

@Test func forgetAndOverwriteCanBeUndone() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let fact = try await memory.remember("My cat is Pixel.", source: "my cat is Pixel")
    try await memory.forget(id: fact.id)
    #expect(await memory.facts().isEmpty)
    let forgotten = try #require(await memory.journal().first)
    #expect(forgotten.operation == "forget")
    try await memory.undo(forgotten.id)
    #expect(await memory.facts().map(\.text) == ["My cat is Pixel."])

    let created = try #require(await memory.journal().first { $0.operation == "remember" })
    try await memory.undo(created.id)
    #expect(await memory.facts().isEmpty)
    let undone = try #require(await memory.journal().first)
    #expect(undone.operation == "undo")
    try await memory.undo(undone.id)
    #expect(await memory.facts().count == 1)
}

@Test func unknownIDsAreReportedNotIgnored() async throws {
    let memory = store(tempDirectory())
    await #expect(throws: MemoryError.unknown("nope")) { try await memory.forget(id: "nope") }
    await #expect(throws: MemoryError.unknown("nope")) { try await memory.undo("nope") }
    #expect(await memory.fact(id: "../etc/passwd") == nil)
}

@Test func secretsAndBadInputAreRefusedAndNothingIsWritten() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    await #expect(throws: MemoryError.secret) { try await memory.remember("The key is sk-proj-abcdefghijklmnopqrstuvwx", source: "key") }
    await #expect(throws: MemoryError.secret) { try await memory.remember("Wifi is fine", source: "my password is hunter2") }
    await #expect(throws: MemoryError.empty) { try await memory.remember("  \n ", source: "x") }
    await #expect(throws: MemoryError.missingSource) { try await memory.remember("Likes tea", source: " ") }
    await #expect(throws: MemoryError.tooLong(300)) { try await memory.remember(String(repeating: "a ", count: 151), source: "x") }
    #expect(try await memory.remember(String(repeating: "a", count: 300), source: "x").text.count == 300)
    #expect(await memory.facts().count == 1)
}

@Test func secretGuardCatchesCredentialsAndLeavesOrdinaryFactsAlone() {
    for secret in ["sk-ant-api03-abcdefghijklmnopqrstu", "ghp_abcdefghijklmnopqrstuvwxyz0123456789", "AKIAIOSFODNN7EXAMPLE",
                   "xoxb-123456789012-abcdef", "-----BEGIN RSA PRIVATE KEY-----", "Authorization: Bearer abcdefghijklmnop12345",
                   "eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.SflKxwRJSMeKKF2QT4", "postgres://admin:s3cret@db.local/app",
                   "my password is hunter2", "api key: abc", "PIN = 4821", "card 4111 1111 1111 1111",
                   "token 9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c"] {
        #expect(SecretGuard.looksSecret(secret), "\(secret)")
    }
    for fine in ["The user's cat is named Pixel.", "Prefers dark mode and metric units.", "Lives in Lisbon, born 1990-04-12.",
                 "Phone model is iPhone 16 Pro.", "Works on /Users/me/Projects/rick-app/Sources", "Order number 12345678 shipped",
                 "Passwords are managed in 1Password", "Wants a reminder at 4111 Main Street"] {
        #expect(!SecretGuard.looksSecret(fine), "\(fine)")
    }
}

@Test func unreadableFilesAreSkippedButNeverDeleted() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let good = try await memory.remember("Likes oat milk.", source: "i like oat milk")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let bad: [String: Data] = [
        "binary.md": Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]),
        "open.md": Data("---\nsource: \"x\"\nno end".utf8),
        "empty.md": Data(),
        "huge.md": Data(String(repeating: "word ", count: 10_000).utf8),
        "frontmatter-only.md": Data("---\ncreated: 2026-01-01T00:00:00Z\n---\n".utf8)
    ]
    for (name, data) in bad { try data.write(to: folder.appendingPathComponent(name)) }
    #expect(await memory.facts().map(\.id) == [good.id])
    for name in bad.keys { #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)) }
}

@Test func aHandWrittenFileWithoutFrontMatterIsAFact() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "Speaks Portuguese.\nAlso French.\n".write(to: folder.appendingPathComponent("languages.md"), atomically: true, encoding: .utf8)
    try "ignored".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
    let facts = await store(folder).facts()
    #expect(facts.map(\.id) == ["languages"])
    #expect(facts.first?.text == "Speaks Portuguese. Also French.")
    #expect(try await store(folder).forget(id: "languages").text == "Speaks Portuguese. Also French.")
}

@Test func aHugeFolderIsReadOnlyUpToTheScanLimitNewestFirst() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let total = MemoryStore.scanLimit + 200
    for index in 0..<total {
        let url = folder.appendingPathComponent("fact-\(index).md")
        try "Fact number \(index)".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))], ofItemAtPath: url.path)
    }
    let facts = await store(folder).facts()
    #expect(facts.count == MemoryStore.scanLimit)
    #expect(facts.first?.id == "fact-\(total - 1)")
    #expect(facts.last?.id == "fact-\(total - MemoryStore.scanLimit)")
    #expect(await store(folder).fact(id: "fact-0")?.text == "Fact number 0")
}

@Test func concurrentWritesAllLandAndIdenticalOnesCollapse() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    await withTaskGroup(of: Void.self) { group in
        for index in 0..<40 { group.addTask { _ = try? await memory.remember("Distinct fact \(index)", source: "q") } }
        for _ in 0..<20 { group.addTask { _ = try? await memory.remember("Same fact", source: "q") } }
    }
    #expect(await memory.facts().count == 41)
    #expect(await memory.facts().filter { $0.text == "Same fact" }.count == 1)
    let other = MemoryStore(directory: folder)
    let pair = await withTaskGroup(of: String?.self) { group in
        group.addTask { try? await memory.remember("From one store", source: "q").id }
        group.addTask { try? await other.remember("From another store", source: "q").id }
        return await group.reduce(into: [String?]()) { $0.append($1) }
    }
    #expect(Set(pair.compactMap { $0 }).count == 2)
    #expect(await memory.facts().count == 43)
}

@Test func theJournalKeepsOnlyTheNewestEntries() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    for index in 0..<(MemoryStore.journalLimit + 15) { _ = try await memory.remember("Fact \(index)", source: "q") }
    let journal = await memory.journal()
    #expect(journal.count == MemoryStore.journalLimit)
    #expect(journal.first?.after?.contains("Fact \(MemoryStore.journalLimit + 14)") == true)
}

@Test func searchRanksSharedWordsFirstThenRecency() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    try await memory.remember("The user's cat is named Pixel.", source: "q")
    try await memory.remember("The user drinks oat milk.", source: "q")
    try await memory.remember("The user's dog is named Rex.", source: "q")
    #expect(await memory.find("What is my cat called?").map(\.text) == ["The user's cat is named Pixel."])
    #expect(await memory.find("which pets are named?").map(\.text) == ["The user's dog is named Rex.", "The user's cat is named Pixel."])
    #expect(await memory.find("zzz").isEmpty)
    let snapshot = await memory.snapshot(matching: "my cat", characters: 1_000)
    #expect(snapshot.hasPrefix(MemoryStore.header + "\n- The user's cat is named Pixel."))
    #expect(snapshot.split(separator: "\n").map(String.init).dropFirst().count == 3)
}

@Test func theSnapshotNeverExceedsItsBudgetAndSkipsFactsThatDoNotFit() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    for index in 0..<50 { try await memory.remember("Fact \(index) " + String(repeating: "x", count: 40), source: "q") }
    for budget in [0, 50, MemoryStore.header.count, 300, 720, 4_000] {
        let snapshot = await memory.snapshot(matching: "fact", characters: budget)
        #expect(snapshot.count <= budget)
    }
    try await memory.remember("Tiny", source: "q")
    let tight = await memory.snapshot(matching: "tiny", characters: MemoryStore.header.count + 10)
    #expect(tight == MemoryStore.header + "\n- Tiny")
}

@Test func theSnapshotBudgetScalesWithTheContextWindow() {
    #expect(MemoryStore.snapshotCharacters(contextTokens: 8_192) == 716)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 16_384) == 1_433)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 1_000_000) == MemoryStore.snapshotCeiling)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 0) == 0)
    #expect(MemoryStore.snapshotCharacters(contextTokens: -5) == 0)
}

@Test func changesInTheSameMillisecondStayInTheOrderTheyHappened() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    for number in 0..<20 {
        let fact = try await memory.remember("Fact \(number) about cats.", source: "fact \(number)")
        try await memory.forget(id: fact.id)
        #expect(try #require(await memory.journal().first).operation == "forget")
    }
}
