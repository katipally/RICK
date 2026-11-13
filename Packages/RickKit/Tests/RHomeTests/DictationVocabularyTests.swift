import Testing
@testable import RHome

@Suite struct DictationVocabularyTests {
    @Test func picksProperNounsAndUnusualWordsButNotSentenceStarts() {
        let terms = DictationVocabulary.terms(in: "Yesterday I met Priya at Stripe. Then we fixed parseURL and the HTTP2 client in my_module.")
        #expect(Set(terms) == ["Priya", "Stripe", "parseURL", "HTTP2", "my_module"])
    }

    @Test func ranksByFrequencyThenNearestTheEnd() {
        let terms = DictationVocabulary.terms(in: "ask Zed and Mira then Kofi, later Mira again")
        #expect(terms == ["Mira", "Kofi", "Zed"])
    }

    @Test func titlesTreatEveryCapitalAsAName() {
        #expect(DictationVocabulary.terms(in: "Quarterly Review Notion", titleCase: true).count == 3)
    }

    @Test func emptyHugeAndNonEnglishTextAreHandled() {
        #expect(DictationVocabulary.terms(in: "").isEmpty)
        #expect(DictationVocabulary.terms(in: "今日は東京で会議があります").isEmpty)
        #expect(DictationVocabulary.terms(in: "we met Łukasz and Дмитрий there").contains("Дмитрий"))
        let huge = "Early " + String(repeating: "x ", count: 500_000) + "met Anya"
        #expect(DictationVocabulary.terms(in: huge) == ["Anya"])
        #expect(DictationVocabulary.terms(in: String(repeating: "A", count: 10_000)).isEmpty)
    }

    @Test func dictionaryComesFirstDedupedAndCapped() {
        var vocabulary = DictationVocabulary()
        vocabulary.remember("ping Nadia about Kubernetes")
        let merged = vocabulary.merged(dictionary: ["kubernetes", "Rick"], fieldText: "with Nadia and Omar", windowTitle: "Design Sync")
        #expect(Array(merged.prefix(2)) == ["kubernetes", "Rick"])
        #expect(merged.filter { $0.lowercased() == "kubernetes" }.count == 1)
        #expect(merged.filter { $0.lowercased() == "nadia" }.count == 1)

        let many = (0..<DictationVocabulary.maxTerms).map { "Word\($0)" }
        let capped = vocabulary.merged(dictionary: many, fieldText: "met Zoe", windowTitle: nil)
        #expect(capped == many)
        let text = (0..<500).map { "met Person\($0)x" }.joined(separator: " ")
        #expect(DictationVocabulary().merged(dictionary: [], fieldText: text, windowTitle: text).count <= DictationVocabulary.maxTerms)
    }

    @Test func remembersOnlyTheLastTen() {
        var vocabulary = DictationVocabulary()
        for index in 0..<15 { vocabulary.remember("met Person\(index)x") }
        let merged = vocabulary.merged(dictionary: [], fieldText: nil, windowTitle: nil)
        #expect(merged.count == DictationVocabulary.maxRecent)
        #expect(merged.first == "Person14x")
        #expect(!merged.contains("Person0x"))
        vocabulary.forget()
        #expect(vocabulary.merged(dictionary: [], fieldText: nil, windowTitle: nil).isEmpty)
    }
}
