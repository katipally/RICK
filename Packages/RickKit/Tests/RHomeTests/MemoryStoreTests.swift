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

private func store(_ directory: URL) -> MemoryStore { MemoryStore(directory: directory, now: ticking(), embedder: nil) }

@Test func anEmptyOrMissingFolderYieldsNothingAndCreatesNothing() async throws {
    let folder = tempDirectory()
    let memory = store(folder)
    #expect(await memory.facts().isEmpty)
    #expect(await memory.find("anything").isEmpty)
    #expect(await memory.standingNote(characters: 1_000) == "")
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

@Test func theSameFactWordedAgainIsRefreshedNotDuplicated() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let first = try await memory.remember("The user's favorite number is 42.", source: "my favorite number is 42")
    for wording in ["User's favorite number is 42", "Favorite number: 42", "the user's favorite number is 42!"] {
        let again = try await memory.remember(wording, source: "my favorite number is 42")
        #expect(again.id == first.id && again.created == first.created && again.seen! > first.created, Comment(rawValue: wording))
    }
    #expect(await memory.facts().count == 1)
    let other = try await memory.remember("The user's favorite number is 43.", source: "my favorite number is 43")
    let count = await memory.facts().count
    #expect(other.id != first.id && count == 2, "a different number is a different fact")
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

@Test func removalIsReportedForForgettingAndForUndoingASaveButNotForRestoring() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let removed = OSAllocatedUnfairLock(initialState: [String]())
    await memory.whenRemoved { id in removed.withLock { $0.append(id) } }
    let fact = try await memory.remember("My cat is Pixel.", source: "my cat is Pixel")
    #expect(removed.withLock { $0 }.isEmpty)
    try await memory.forget(id: fact.id)
    #expect(removed.withLock { $0 } == [fact.id])
    try await memory.undo(try #require(await memory.journal().first).id)
    #expect(removed.withLock { $0 } == [fact.id], "restoring a fact is not a removal")
    let saved = try #require(await memory.journal().first { $0.operation == "remember" })
    try await memory.undo(saved.id)
    #expect(removed.withLock { $0 } == [fact.id, fact.id], "undoing the save removes it again")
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

@Test func theIndexKeptAcrossSavesAlwaysMatchesWhatAFreshStoreReads() async throws {
    for seeded in [20, MemoryStore.scanLimit + 40] {
        let folder = tempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<seeded {
            let url = folder.appendingPathComponent("fact-\(index).md")
            try "Fact number \(index)".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))], ofItemAtPath: url.path)
        }
        let memory = store(folder), other = store(folder)
        func agrees(_ step: String) async { #expect(await memory.facts() == (await store(folder).facts()), "\(seeded) files, after \(step)") }
        _ = await memory.facts()
        let added = try await memory.remember("A brand new fact", source: "q")
        await agrees("remember")
        try await memory.revise(id: added.id, text: "A revised fact")
        await agrees("revise")
        _ = try await memory.forget(id: "fact-\(seeded - 1)")
        await agrees("forget")
        try await other.remember("Saved by another store", source: "q")
        _ = try await memory.remember("Then saved here", source: "q")
        await agrees("a save by another store")
        try await memory.updateProfile("Name: Ada")
        await agrees("a profile change")
        #expect(await memory.facts().count == min(seeded + 2, MemoryStore.scanLimit))
    }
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
    let other = MemoryStore(directory: folder, embedder: nil)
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
}

@Test func theStandingNoteHoldsTheProfileAndStatedPreferencesInIdOrder() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    try await memory.updateProfile("Name: Sam")
    try await memory.remember("The user's cat is named Pixel.", source: "q")
    try await memory.remember("The user prefers short replies.", source: "q", kind: .preference)
    try await memory.remember("The user guesses they like tea.", source: "q", kind: .preference, status: .tentative)
    let note = await memory.standingNote(characters: 1_000)
    #expect(note == MemoryStore.header + "\n[profile] Name: Sam\n- The user prefers short replies.")
    #expect(await memory.standingNote(characters: 1_000) == note, "the same bytes on every read")
    #expect(!MemoryStore.header.contains("without a tool"))
}

@Test func theStandingNoteDoesNotChangeWhenAFactThatIsNotAPreferenceIsAdded() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    try await memory.remember("The user prefers short replies.", source: "q", kind: .preference)
    let before = await memory.standingNote(characters: 1_000)
    try await memory.remember("The user's cat is named Pixel.", source: "q")
    try await memory.remember("The user flies to Oslo.", source: "q", kind: .plan, until: "2999-01-01")
    #expect(await memory.standingNote(characters: 1_000) == before)
    try await memory.remember("The user wants answers in English.", source: "q", kind: .preference)
    #expect(await memory.standingNote(characters: 1_000) != before)
}

@Test func theStandingNoteNeverExceedsItsBudgetAndSkipsLinesThatDoNotFit() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    for index in 0..<50 { try await memory.remember("Preference \(index) " + String(repeating: "x", count: 40), source: "q", kind: .preference) }
    for budget in [0, 50, MemoryStore.header.count, 300, 720, 4_000] {
        #expect(await memory.standingNote(characters: budget).count <= budget)
    }
    try await memory.remember("Tiny", source: "q", kind: .preference)
    let tight = await memory.standingNote(characters: MemoryStore.header.count + 10)
    #expect(tight == MemoryStore.header + "\n- Tiny")
}

@Test func theStandingNoteBudgetScalesWithTheContextWindow() {
    #expect(MemoryStore.snapshotCharacters(contextTokens: 8_192) == 716)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 16_384) == 1_433)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 1_000_000) == MemoryStore.snapshotCeiling)
    #expect(MemoryStore.snapshotCharacters(contextTokens: 0) == 0)
    #expect(MemoryStore.snapshotCharacters(contextTokens: -5) == 0)
}

@Test func changesInTheSameMillisecondStayInTheOrderTheyHappened() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, now: { Date(timeIntervalSince1970: 1_800_000_000) }, embedder: nil)
    for number in 0..<20 {
        let fact = try await memory.remember("Fact \(number) about cats.", source: "fact \(number)")
        try await memory.forget(id: fact.id)
        #expect(try #require(await memory.journal().first).operation == "forget")
    }
}

/// Words that mean the same share a dimension, so a query with none of a fact's words still lands beside it. Text with none of them has no vector.
private let concepts = [["cat", "feline", "kitten"], ["milk", "dairy"], ["dog", "canine", "puppy"], ["boat", "sailboat", "vessel"]]

private func fakeEmbedder(_ revision: String = "fake-1", calls: OSAllocatedUnfairLock<Int> = OSAllocatedUnfairLock(initialState: 0)) -> MemoryEmbedder {
    MemoryEmbedder(revision: revision) { text in
        calls.withLock { $0 += 1 }
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let vector = concepts.map { Float($0.filter(words.contains).count) }
        return vector.contains { $0 > 0 } ? vector : nil
    }
}

private func fact(_ id: String, _ text: String) -> MemoryFact { MemoryFact(id: id, text: text, source: "q", created: .distantPast) }

@Test func rankFusionRewardsAgreementAndOnlyOrderMatters() {
    let facts = [fact("a", "alpha one"), fact("b", "beta"), fact("c", "gamma"), fact("d", "delta")]
    let similarity: [String: Float] = ["b": 0.9, "c": 0.8, "a": 0.5, "d": 0.4]
    #expect(MemoryStore.fused(facts, against: "alpha", similarity: similarity).map(\.fact.id) == ["a", "b", "c", "d"])
    #expect(MemoryStore.fused(facts, against: "zzz", similarity: similarity).map(\.fact.id) == ["b", "c", "a", "d"])
    #expect(MemoryStore.fused(facts, against: "alpha", similarity: similarity.mapValues { $0 / 100 }).map(\.fact.id) == ["a", "b", "c", "d"])
    #expect(MemoryStore.fused(facts, against: "zzz", similarity: ["b": 0.2, "c": 0.01]).allSatisfy { $0.score == 0 })
    let neither = MemoryStore.fused(facts, against: "zzz", similarity: [:])
    #expect(neither.map(\.fact.id) == ["a", "b", "c", "d"] && neither.allSatisfy { $0.score == 0 })
}

@Test func aSynonymQueryRanksTheRightFactFirstWhereSharedWordsMissIt() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let meaning = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder())
    for text in ["The user's cat is named Pixel.", "The user drinks oat milk.", "The user's dog is named Rex."] { try await meaning.remember(text, source: "q") }
    #expect(await meaning.search("what is my feline called", limit: 5).map(\.text) == ["The user's cat is named Pixel."])
    #expect(await meaning.search("zzz", limit: 5).isEmpty)

    let words = store(folder)
    #expect(await words.search("what is my feline called", limit: 5).isEmpty)
}

@Test func withoutAWorkingEmbedderSearchFallsBackToSharedWords() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let words = store(folder)
    for text in ["The user's cat is named Pixel.", "The user drinks oat milk.", "The user's dog is named Rex."] { try await words.remember(text, source: "q") }
    let broken = MemoryStore(directory: folder, now: ticking(), embedder: MemoryEmbedder(revision: "none") { _ in nil })
    for query in ["which pets are named?", "my cat", "zzz"] {
        #expect(await broken.search(query, limit: 5) == (await words.search(query, limit: 5)))
    }
    try await broken.remember("Likes tea.", source: "q")
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".vectors").path))
}

@Test func aSlowEmbedderIsAbandonedAfterTheBudgetAndSharedWordsAnswer() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try await store(folder).remember("The user's cat is named Pixel.", source: "q")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let slow = MemoryStore(directory: folder, now: ticking(), embedder: MemoryEmbedder(revision: "slow") { _ in release.wait(); return nil })
    #expect(await slow.search("what is my cat called", limit: 5).map(\.text) == ["The user's cat is named Pixel."])
}

@Test func eachFactIsEmbeddedOnceAndTheCacheFollowsEditsForgetUndoAndTheModel() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let calls = OSAllocatedUnfairLock(initialState: 0)
    var embedded: Int { calls.withLock { $0 } }
    func vectorFile(_ id: String) -> URL { folder.appendingPathComponent(".vectors/\(id).vec") }
    func header(_ id: String) -> String? {
        (try? Data(contentsOf: vectorFile(id))).map { data in String(decoding: data.prefix { $0 != 10 }, as: UTF8.self) }
    }
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder(calls: calls))

    let cat = try await memory.remember("My cat is Pixel.", source: "q")
    #expect(embedded == 1)
    #expect(header(cat.id)?.hasPrefix("fake-1\t") == true)
    #expect(await memory.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(await memory.search("a kitten", limit: 5).map(\.id) == [cat.id])
    #expect(embedded == 3)

    let first = header(cat.id)
    try await memory.remember("my cat is pixel", source: "q")
    #expect(embedded == 4)
    #expect(header(cat.id) != first)

    try await memory.forget(id: cat.id)
    #expect(!FileManager.default.fileExists(atPath: vectorFile(cat.id).path))
    let forgotten = try #require(await memory.journal().first)
    try await memory.undo(forgotten.id)
    #expect(!FileManager.default.fileExists(atPath: vectorFile(cat.id).path))
    #expect(await memory.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(embedded == 6 && FileManager.default.fileExists(atPath: vectorFile(cat.id).path))

    try "My cat is Pixel the great.".write(to: folder.appendingPathComponent(cat.id + ".md"), atomically: true, encoding: .utf8)
    await memory.refresh()
    #expect(await memory.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(embedded == 8)

    let upgraded = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder("fake-2", calls: calls))
    #expect(await upgraded.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(embedded == 10 && header(cat.id)?.hasPrefix("fake-2\t") == true)
    _ = await upgraded.search("my feline", limit: 5)
    #expect(embedded == 11)

    let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".vectors").path)
    #expect(leftovers == [cat.id + ".vec"])
}

@Test func vectorsOfFactsDeletedByHandAreSweptOnTheNextSave() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder())
    let gone = try await memory.remember("The user's cat is named Pixel.", source: "q")
    let kept = try await memory.remember("The user's dog is named Rex.", source: "q")
    try FileManager.default.removeItem(at: folder.appendingPathComponent(gone.id + ".md"))
    let added = try await memory.remember("The user sails a boat.", source: "q")
    let vectors = Set(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".vectors").path))
    #expect(vectors == [kept.id + ".vec", added.id + ".vec"])
}

@Test func aVectorWithNaNOrTheWrongDimensionIsReEmbeddedAndAWriteAfterForgetLeavesNoFile() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let calls = OSAllocatedUnfairLock(initialState: 0)
    var embedded: Int { calls.withLock { $0 } }
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder(calls: calls), embedBudget: .seconds(30))
    let cat = try await memory.remember("My cat is Pixel.", source: "q")
    let file = folder.appendingPathComponent(".vectors/\(cat.id).vec")
    let good = try Data(contentsOf: file)
    let end = try #require(good.firstIndex(of: 10))
    let header = good[...end]

    try (header + [UInt8](repeating: 0xFF, count: 16)).write(to: file)
    #expect(await memory.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(try Data(contentsOf: file) == good)

    try (header + [UInt8](repeating: 0, count: 8)).write(to: file)
    let before = embedded
    let reopened = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder(calls: calls), embedBudget: .seconds(30))
    #expect(await reopened.search("my feline", limit: 5).map(\.id) == [cat.id])
    #expect(embedded == before + 2)
    #expect(try Data(contentsOf: file) == good)

    #expect(await memory.search("my feline", limit: -3).isEmpty)

    let orphans = MemoryVectors(directory: folder.appendingPathComponent(".orphans"), embedder: fakeEmbedder(), isAlive: { _ in false })
    #expect(orphans.vector(id: "gone", text: "My cat is Pixel.") != nil)
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".orphans/gone.vec").path))
}

@Test func warmingEmbedsEveryFactThatHasNoVector() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let calls = OSAllocatedUnfairLock(initialState: 0)
    try await store(folder).remember("The user's cat is named Pixel.", source: "q")
    try await store(folder).remember("The user's dog is named Rex.", source: "q")
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder(calls: calls))
    await memory.warm()
    let vectors = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(".vectors").path)
    #expect(vectors.count == 2)
    let embedded = calls.withLock { $0 }
    await memory.warm()
    #expect(calls.withLock { $0 } == embedded)
}

@Test func warmingRunsOnceWhenAskedTogether() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let calls = OSAllocatedUnfairLock(initialState: 0)
    try await store(folder).remember("The user's cat is named Pixel.", source: "q")
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder(calls: calls))
    async let first: Void = memory.warm()
    async let second: Void = memory.warm()
    _ = await (first, second)
    #expect(calls.withLock { $0 } == 2)
}

@Test func chatSavedFactsShowAsLearnedAndUndoRemovesThem() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let since = Date(timeIntervalSince1970: 1_800_000_000)
    let tea = try await memory.remember("The user likes green tea.", source: "remember I like green tea", origin: "chat")
    try await memory.updateProfile("Name: Sam")
    await memory.refresh()
    #expect(await memory.learned(since: since).map(\.id) == [tea.id])
    try await memory.undoChange(to: tea.id)
    #expect(await memory.learned(since: since).isEmpty)
}

@Test func aFewCharactersCannotHideAMegabyteOfCombiningMarks() throws {
    let bomb = "e" + String(repeating: "\u{0301}", count: 100_000)
    #expect(bomb.count == 1 && !bomb.fits(characters: MemoryStore.maxFactCharacters))
    #expect(throws: MemoryError.tooLong(MemoryStore.maxFactCharacters)) { try MemoryStore.checked(fact: bomb, source: "said so") }
    let checked = try MemoryStore.checked(fact: "Short fact", source: String(repeating: "ab\u{0301}\u{0302}\u{0303}", count: 10_000))
    #expect(checked.source.utf8.count <= MemoryStore.maxSourceCharacters * String.bytesPerCharacter)
    let family = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: MemoryStore.maxFactCharacters)
    #expect(family.fits(characters: MemoryStore.maxFactCharacters), "real emoji sequences still fit")
    #expect("héllo wörld".fits(characters: 11) && !"héllo wörld".fits(characters: 10))
    #expect("abcdef".clipped(characters: 3) == "abc" && bomb.clipped(characters: 5).utf8.count <= 5 * String.bytesPerCharacter)
}

@Test func aSearchOfNoFactsEmbedsNothing() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let embeds = OSAllocatedUnfairLock(initialState: 0)
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: MemoryEmbedder(revision: "counting") { _ in embeds.withLock { $0 += 1 }; return [1, 0] })
    #expect(await memory.search("what is my cat called", limit: 5).isEmpty)
    #expect(await memory.recall(matching: "what is my cat called", shown: "", since: .distantPast, characters: 1_000).isEmpty)
    #expect(embeds.withLock { $0 } == 0, "a query is embedded to compare it with facts, and there are none")
    _ = try await memory.remember("The user's cat is called Pixel.", source: "my cat is called Pixel")
    embeds.withLock { $0 = 0 }
    #expect(await memory.search("what is my cat called", limit: 5).count == 1)
    #expect(embeds.withLock { $0 } > 0)
}

@Test func recallIsItsCandidatesFilteredByWhatTheStandingNoteShowed() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    for text in ["The user's cat is called Pixel.", "The user's dog is called Rex.", "The user lives in Lisbon."] { _ = try await memory.remember(text, source: text) }
    let shown = "\n- The user's cat is called Pixel."
    let since = Date(timeIntervalSince1970: 0)
    let direct = await memory.recall(matching: "cat dog", shown: shown, since: since, characters: 1_000)
    let split = MemoryStore.recalled(from: await memory.recallCandidates(matching: "cat dog", since: since), shown: shown, characters: 1_000)
    #expect(direct == split)
    #expect(!direct.contains { $0.text.contains("Pixel") }, "a fact the standing note lists is not repeated")
    #expect(direct.contains { $0.text.contains("Rex") })
}

@Test func anOldFileLoadsWithDefaultsAndAnUnknownKeyIsIgnored() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "---\ncreated: 2026-11-01T12:00:00Z\nsource: \"my cat is Pixel\"\norigin: chat\nmood: happy\n---\nThe user's cat is Pixel.\n".write(to: folder.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
    try "The user likes tea.\n".write(to: folder.appendingPathComponent("hand.md"), atomically: true, encoding: .utf8)
    try "---\nkind: bogus\nstatus: nonsense\nuntil: soon\nconfirmations: 0\n---\nThe user likes jam.\n".write(to: folder.appendingPathComponent("odd.md"), atomically: true, encoding: .utf8)
    let facts = await store(folder).facts()
    for id in ["old", "hand", "odd"] {
        let fact = try #require(facts.first { $0.id == id })
        #expect(fact.kind == .fact && fact.status == .stated && fact.on == nil && fact.until == nil && fact.confirmations == 1 && fact.seen == nil && fact.supersedes == nil && fact.archive == nil)
        #expect(fact.lastSeen == fact.created)
    }
    #expect(try #require(facts.first { $0.id == "old" }).origin == "chat")
}

@Test func theNewKeysRoundTripAndAPlainFactWritesNoneOfThem() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let plain = try await memory.remember("The user's cat is named Pixel.", source: "q")
    #expect(!(try String(contentsOf: folder.appendingPathComponent(plain.id + ".md"), encoding: .utf8)).contains("kind:"))
    let trip = try await memory.remember("The user flies to Oslo.", source: "q", kind: .plan, status: .tentative, on: "2999-03-04", until: "2999-03-09")
    let loaded = try #require(await store(folder).fact(id: trip.id))
    #expect(loaded.kind == .plan && loaded.status == .tentative && loaded.on == "2999-03-04" && loaded.until == "2999-03-09" && loaded.labeled == "The user flies to Oslo. (on 2999-03-04 until 2999-03-09)")
    await #expect(throws: MemoryError.date("2999-02-30")) { try await memory.remember("x", source: "q", until: "2999-02-30") }
    await #expect(throws: MemoryError.date("tomorrow")) { try await memory.remember("x", source: "q", on: "tomorrow") }
}

@Test func aFactPastItsUntilDateIsHiddenFromEveryReader() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    try await memory.remember("The user is in Paris.", source: "q", until: "2020-01-01")
    try await memory.remember("The user is in Rome.", source: "q", until: "2999-01-01")
    #expect(await memory.list().map(\.text) == ["The user is in Rome."])
    #expect(await memory.search("user", limit: 5).map(\.text) == ["The user is in Rome."])
    #expect(await memory.recall(matching: "Paris Rome", shown: "", since: .distantPast, characters: 1_000).map(\.text) == ["The user is in Rome."])
    #expect(await memory.facts().count == 2, "the file stays until maintenance archives it")
}

@Test func rememberingTheSameFactAgainConfirmsItAndKeepsItsDateAndOrigin() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let first = try await memory.remember("The user's cat is named Pixel.", source: "first", origin: "chat", status: .tentative)
    let again = try await memory.remember("the user's cat is named pixel", source: "second", origin: "", status: .stated)
    #expect(again.id == first.id && again.created == first.created && again.origin == "chat")
    #expect(again.confirmations == 2 && again.seen != nil && again.seen! > first.created && again.status == .stated)
    #expect(await memory.facts().count == 1)
    #expect(try #require(await memory.fact(id: first.id)).confirmations == 2)
}

@Test func archivingMovesTheFileOutOfSearchJournalsItAndUndoBringsItBack() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, now: ticking(), embedder: fakeEmbedder())
    let fact = try await memory.remember("The user's cat is named Pixel.", source: "q", origin: "chat")
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".vectors").path))
    let archived = try await memory.archive(id: fact.id, reason: .contradicted, by: "reflect")
    #expect(archived.archive?.reason == .contradicted)
    #expect(await memory.facts().isEmpty)
    let kept = try #require(await memory.archived().first)
    #expect(kept.id == fact.id && kept.text == fact.text && kept.archive?.by == "reflect" && kept.archive?.reason == .contradicted)
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(fact.id + ".md").path))
    #expect(await memory.search("cat", limit: 5).isEmpty)
    let entry = try #require(await memory.lastChange(of: fact.id))
    #expect(entry.operation == "archive" && entry.before != nil && entry.after == nil)

    try await memory.undo(entry.id)
    let left = await memory.archived()
    #expect(await memory.facts().map(\.id) == [fact.id] && left.isEmpty)
    #expect(try #require(await memory.fact(id: fact.id)).created == fact.created)
}

@Test func restoringAnArchivedFactIsItselfUndoable() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let fact = try await memory.remember("The user's cat is named Pixel.", source: "q", origin: "chat")
    try await memory.archive(id: fact.id, reason: .manual, by: "user")
    let back = try await memory.restore(id: fact.id)
    #expect(back.archive == nil && back.text == fact.text)
    let afterRestore = await memory.archived()
    #expect(await memory.facts().map(\.id) == [fact.id] && afterRestore.isEmpty)
    try await memory.undoChange(to: fact.id)
    let afterUndo = await memory.archived().map(\.id)
    #expect(await memory.facts().isEmpty && afterUndo == [fact.id], "undoing a restore archives it again")
    await #expect(throws: MemoryError.unknown("nope")) { try await memory.restore(id: "nope") }
    await #expect(throws: MemoryError.unknown("nope")) { try await memory.archive(id: "nope", reason: .manual, by: "user") }
}

@Test func aReplacementIsSavedBeforeTheOldFactIsArchivedAsSuperseded() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let old = try await memory.remember("The user lives in Oslo.", source: "q", origin: "chat")
    let new = try await memory.remember("The user lives in Bergen.", source: "q", origin: "chat", replacing: old.id)
    #expect(new.supersedes == old.id)
    #expect(await memory.facts().map(\.id) == [new.id])
    let kept = try #require(await memory.archived().first)
    #expect(kept.id == old.id && kept.archive?.reason == .superseded && kept.archive?.by == new.id)
    let journal = await memory.journal().map { "\($0.operation):\($0.factID)" }
    #expect(journal == ["archive:\(old.id)", "remember:\(new.id)", "remember:\(old.id)"], "the new fact is written first, newest entry first here")
    await #expect(throws: MemoryError.unknown("nope")) { try await memory.remember("x", source: "q", replacing: "nope") }
    #expect(await memory.facts().count == 1, "nothing is written when the fact to replace is missing")
}

@Test func anAgentCannotReplaceOrArchiveTheSharedMemoryThroughReplacing() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let shared = try await memory.remember("The user lives in Oslo.", source: "q", origin: "chat")
    await #expect(throws: MemoryError.unknown(shared.id)) { try await memory.remember("The user lives in Bergen.", source: "q", origin: "agent:a", replacing: shared.id) }
    #expect(await memory.facts().map(\.id) == [shared.id])
}

@Test func theRecallPutsATentativeFactAfterAnEqualMatch() {
    let facts = [MemoryFact(id: "t", text: "alpha one", source: "", created: .distantPast, status: .tentative), MemoryFact(id: "s", text: "beta two", source: "", created: .distantPast)]
    #expect(MemoryStore.fused(facts, against: "alpha", similarity: ["s": 0.9]).map(\.fact.id) == ["s", "t"], "equal weight, so the tentative one follows")
}

@Test func whoWroteAFactAndWhatRickDidRoundTripAndAnOldFileLoadsWithout() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let writer = MemoryWriter(path: .reflect, messageID: "m1", surface: "telegram")
    let saved = try await memory.remember("Ask which calendar first.", source: "no, ask", origin: "chat", did: "added it to \"Work\"", writer: writer)
    let loaded = try #require(await store(folder).fact(id: saved.id))
    #expect(loaded == saved)
    #expect(loaded.writer == writer && loaded.did == "added it to \"Work\"" && loaded.written != nil && !loaded.isProtected)
    try "---\ncreated: 2026-11-01T12:00:00Z\nsource: \"q\"\norigin: chat\nvia: alien\n---\nThe user likes jam.\n".write(to: folder.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
    let old = try #require(await memory.fact(id: "old"))
    #expect(old.writer == nil && old.did == nil && old.written == nil && !old.handEdited && !old.isProtected)
    #expect(MemoryWriter.$current.withValue(writer) { MemoryWriter.turn(.tool) } == MemoryWriter(path: .tool, messageID: "m1", surface: "telegram"))
}

@Test func aFileEditedOutsideRickIsProtectedAndStaysSoWhenRickConfirmsIt() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let saved = try await memory.remember("The user likes tea.", source: "tea", origin: "chat", writer: MemoryWriter(path: .reflect))
    let written = try #require(saved.written)
    try FileManager.default.setAttributes([.modificationDate: written.addingTimeInterval(10)], ofItemAtPath: folder.appendingPathComponent(saved.id + ".md").path)
    #expect(await store(folder).fact(id: saved.id)?.isProtected == true)
    try "---\ncreated: 2026-11-01T12:00:00Z\nsource: \"jam\"\norigin: chat\nvia: reflect\nwritten: 2026-11-01T12:00:00Z\n---\nThe user likes jam.\n".write(to: folder.appendingPathComponent("jam.md"), atomically: true, encoding: .utf8)
    await memory.refresh()
    #expect(try await memory.remember("The user likes jam.", source: "jam", origin: "chat", writer: MemoryWriter(path: .reflect)).id == "jam")
    #expect(await store(folder).fact(id: "jam")?.isProtected == true)
    let settings = try await memory.remember("The user has a cat.", source: "cat", origin: "chat")
    try await memory.revise(id: settings.id, text: "The user has a black cat.", writer: MemoryWriter(path: .settings))
    #expect(await memory.fact(id: settings.id)?.isProtected == true)
}

@Test func aPassUndoesAsOneGroupAndSkipsWhatChangedSince() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let kept = try await memory.remember("The user likes tea.", source: "tea", origin: "chat")
    let ids: [String] = try await MemoryJournalEntry.$currentGroup.withValue("reflect-1") {
        let cat = try await memory.remember("The user has a cat.", source: "cat", origin: "chat")
        let dog = try await memory.remember("The user has a dog.", source: "dog", origin: "chat")
        try await memory.revise(id: kept.id, text: "The user likes green tea.")
        return [cat.id, dog.id]
    }
    try await memory.revise(id: ids[1], text: "The user has two dogs.")
    let passes = await memory.passes(since: .distantPast)
    #expect(passes.map(\.id) == ["reflect-1"] && passes.first?.entries.count == 3)
    #expect(await memory.passes(since: .distantFuture).isEmpty)
    #expect(await memory.undoGroup("reflect-1") == 2)
    #expect(await memory.fact(id: ids[0]) == nil)
    #expect(await memory.fact(id: ids[1])?.text == "The user has two dogs.")
    #expect(await memory.fact(id: kept.id)?.text == "The user likes tea.")
    #expect(await memory.undoGroup("reflect-1") == 0, "undone already")
}

@Test func forgettingEverythingLeavesOnlyTheReflectMark() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let removed = OSAllocatedUnfairLock(initialState: [String]())
    await memory.whenRemoved { id in removed.withLock { $0.append(id) } }
    let tea = try await memory.remember("The user likes tea.", source: "tea", origin: "chat")
    try await memory.updateProfile("Name: Ada")
    try await memory.archive(id: try await memory.remember("The user has a cat.", source: "cat", origin: "chat").id, reason: .stale, by: "lint")
    try await memory.setReflectMark(ReflectMark(createdAt: .now, messageID: "m1"))
    await memory.noteInjected([tea.id], conversation: "c")
    #expect(try await memory.forgetAll() == 1)
    #expect(removed.withLock { $0 } == [tea.id])
    let (facts, archived, journal, profile, usage) = await (memory.facts(), memory.archived(), memory.journal(), memory.profileLines(), memory.usage())
    #expect(facts.isEmpty && archived.isEmpty && journal.isEmpty && profile.isEmpty && usage.isEmpty)
    #expect(await memory.reflectMark() != nil)
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).isSubset(of: [".reflected", ".lock"]))
    #expect(try await store(tempDirectory()).forgetAll() == 0)
}

@Test func lessonUseIsCountedAndACorrectionCountsOnce() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    await memory.noteInjected(["l1", "l2"], conversation: "c")
    await memory.noteInjected(["l1"], conversation: "d")
    await memory.noteCorrected(conversation: "c")
    await memory.noteCorrected(conversation: "c")
    let usage = await store(folder).usage()
    #expect(usage["l1"]?.injected == 2 && usage["l1"]?.misses == 1 && usage["l2"]?.misses == 1 && usage["l2"]?.lastInjected != nil)
    await memory.noteInjected([], conversation: "e")
    await memory.noteCorrected(conversation: "e")
    #expect(await memory.usage() == usage)
    try Data("junk".utf8).write(to: folder.appendingPathComponent(".usage.json"))
    #expect(await memory.usage().isEmpty)
}

@Test func searchReachesPastTheOldThreeHundredFileWindow() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for index in 0..<350 {
        let url = folder.appendingPathComponent("fact-\(index).md")
        try (index == 0 ? "The user's boat is named Marigold." : "Fact number \(index)").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))], ofItemAtPath: url.path)
    }
    #expect(await store(folder).search("boat Marigold", limit: 3).first?.id == "fact-0")
}

@Test func aRecallLineSaysWhenAFactWasSavedAndHowSureRickIs() {
    let saved = Date(timeIntervalSince1970: 1_800_000_000), said = saved.addingTimeInterval(40 * 86_400)
    let confirmed = MemoryFact(id: "a", text: "The user likes tea.", source: "q", created: saved, seen: said, confirmations: 3)
    #expect(confirmed.recallLine == "The user likes tea. [saved \(MemoryStore.day(saved)), last said \(MemoryStore.day(said)), said 3 times]")
    let guess = MemoryFact(id: "b", text: "The user may like jazz.", source: "q", created: saved, status: .tentative, until: "2999-01-01")
    #expect(guess.recallLine == "The user may like jazz. (until 2999-01-01) [saved \(MemoryStore.day(saved)), inferred]")
}

@Test func onlyWhatRickLearnedOnItsOwnShowsAsLearned() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    _ = try await memory.remember("The user has a cat.", source: "cat", origin: "chat", writer: MemoryWriter(path: .tool))
    let reflected = try await memory.remember("The user likes tea.", source: "tea", origin: "chat", writer: MemoryWriter(path: .reflect))
    #expect(await memory.learned(since: .distantPast).map(\.id) == [reflected.id])
}

@Test func lessonsKeptBeforeCountingBeganGetAFullWindowBeforeTheyExpire() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let lessons = store(folder)
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let old = try await lessons.remember("Ask which calendar first.", source: "ask which calendar", origin: "chat", status: .tentative)
    #expect(await lessons.lintLessons(now: base.addingTimeInterval(300 * 86_400)).isEmpty, "not archived on the first lint")
    #expect(await lessons.usage()[old.id]?.since == base.addingTimeInterval(300 * 86_400))
    #expect(await lessons.lintLessons(now: base.addingTimeInterval(346 * 86_400)) == [.archive(id: old.id, reason: .stale, by: "lint")])
}

@Test func undoingAnUpdateBringsBackWhatItReplacedWithItsWriterAndNoFalseProtection() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let old = try await memory.remember("The user lives in Oslo.", source: "q", origin: "chat", writer: MemoryWriter(path: .reflect))
    try await Task.sleep(for: .seconds(3))
    let new = try await MemoryJournalEntry.$currentGroup.withValue("reflect-2") {
        try await memory.remember("The user lives in Bergen.", source: "q", origin: "chat", replacing: old.id, writer: MemoryWriter(path: .reflect))
    }
    try await memory.undoChange(to: new.id)
    #expect(await memory.facts().map(\.id) == [old.id])
    let back = try #require(await store(folder).fact(id: old.id))
    #expect(back.writer?.path == .reflect && !back.isProtected, "an undone fact is not read as edited by hand")

    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: folder.appendingPathComponent(old.id + ".md").path)
    await memory.refresh()
    try await memory.archive(id: old.id, reason: .stale, by: "lint")
    try await memory.undoChange(to: old.id)
    #expect(await store(folder).fact(id: old.id)?.isProtected == true, "a hand edit stays protected after an undo")
}

@Test func refreshSeesAnEditInPlaceWithoutRereadingTheFolder() async throws {
    let folder = tempDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = store(folder)
    let tea = try await memory.remember("The user likes tea.", source: "tea", origin: "chat")
    #expect(await memory.facts().count == 1)
    let url = folder.appendingPathComponent(tea.id + ".md")
    let edited = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "likes tea", with: "likes green tea")
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(edited.utf8))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: url.path)
    #expect(await memory.facts().map(\.text) == ["The user likes tea."], "the folder's date did not move, so the index stands")
    await memory.refresh()
    #expect(await memory.facts().map(\.text) == ["The user likes green tea."])
}
