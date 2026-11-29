import Foundation
import Testing
@testable import RHome

private func fact(_ id: String, _ text: String) -> MemoryFact { MemoryFact(id: id, text: text, source: "", created: .distantPast) }

@Test func spacedWordsKeepLettersAndDigitsAndDropShortOnes() {
    #expect(Terms.of("Rome in 2026, to go!") == ["rome", "2026"])
    #expect(Terms.of("ab cd", minimum: 2) == ["ab", "cd"])
}

@Test func unspacedScriptsGetABigramForEachPairOfNeighbours() {
    #expect(Terms.of("我喜欢咖啡") == ["我喜", "喜欢", "欢咖", "咖啡"])
    #expect(Terms.of("カタカナ") == ["カタ", "タカ", "カナ"])
    #expect(Terms.of("สวัสดี").count > 1)
}

@Test func aLoneCharacterOfAnUnspacedScriptStaysAndPunctuationSplitsRuns() {
    #expect(Terms.of("猫") == ["猫"])
    #expect(Terms.of("猫。犬") == ["猫", "犬"])
    #expect(Terms.of("tea茶叶") == ["tea", "茶叶"])
}

@Test func emptyAndSymbolOnlyTextHasNoTerms() {
    #expect(Terms.of("").isEmpty && Terms.of("  ...  --- ").isEmpty)
}

@Test func aRareTermWeighsMoreThanOneEveryFactHasAndNoWeightIsZero() {
    let lexicon = Lexicon([fact("a", "user likes tea"), fact("b", "user likes jazz"), fact("c", "user likes chess")])
    let weights = lexicon.weights(of: "user jazz zebra")
    let common = weights["user"], rare = weights["jazz"], unseen = weights["zebra"]
    #expect(common != nil && rare != nil && unseen != nil)
    #expect(common! < rare! && rare! < unseen!)
    #expect(common! > 0, "the Robertson-Sparck Jones form stays above zero even for a term every fact has")
}

@Test func aFactSharingTheRarerTermOutscoresOneSharingTheCommonTerm() {
    let facts = [fact("a", "user likes tea"), fact("b", "user likes jazz"), fact("c", "user likes chess")]
    let lexicon = Lexicon(facts)
    let weights = lexicon.weights(of: "jazz user")
    #expect(lexicon.score(facts[1], weights) > lexicon.score(facts[0], weights))
    #expect(lexicon.score(facts[0], weights) > 0)
}

@Test func replacingAFactMovesItsTermsAndRemovingItFreesThem() {
    var lexicon = Lexicon()
    lexicon.put(fact("a", "cats purr"))
    lexicon.put(fact("a", "dogs bark"))
    #expect(lexicon.score(fact("a", "dogs bark"), lexicon.weights(of: "purr")) == 0)
    #expect(lexicon.score(fact("a", "dogs bark"), lexicon.weights(of: "bark")) > 0)
    lexicon.remove("a")
    lexicon.remove("missing")
    #expect(lexicon.weights(of: "bark")["bark"] == log(1 + 0.5 / 0.5), "with no facts left every term is unseen in an empty store")
}

@Test func aChineseQueryFindsTheFactThatSharesItsBigramsAndFactsSharingNothingStayOut() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lexicon-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let memory = MemoryStore(directory: folder, embedder: nil)
    try await memory.remember("用户喜欢咖啡", source: "q")
    try await memory.remember("用户住在北京", source: "q")
    #expect(await memory.find("咖啡").map(\.text) == ["用户喜欢咖啡"])
    #expect(await memory.find("东京").isEmpty)
}
