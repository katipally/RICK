import Testing
@testable import RHome

@Suite struct DictionaryCorrectorTests {
    @Test func fixesNearMissesAndCasing() {
        let words = ["Kubernetes", "Yash Reddy", "ReadMe"]
        #expect(DictionaryCorrector.correct("deploy to kubernetes now", using: words) == "deploy to Kubernetes now")
        #expect(DictionaryCorrector.correct("deploy to kubernetis now", using: words) == "deploy to Kubernetes now")
        #expect(DictionaryCorrector.correct("email yash reddy.", using: words) == "email Yash Reddy.")
        #expect(DictionaryCorrector.correct("open the read me file", using: words) == "open the ReadMe file")
    }

    @Test func leavesShortAndUnrelatedWordsAlone() {
        #expect(DictionaryCorrector.correct("a rock and a hard place", using: ["Rick"]) == "a rock and a hard place")
        #expect(DictionaryCorrector.correct("the rock band", using: ["Rick"]) == "the rock band")
        #expect(DictionaryCorrector.correct("nothing here", using: []) == "nothing here")
        #expect(DictionaryCorrector.correct("", using: ["Rick"]) == "")
    }

    @Test func wordsTheUserFixedAreSuggested() {
        #expect(DictionaryCorrector.learned(inserted: "ask kubernetis about it", after: "ask Kubernetes about it", known: []) == ["Kubernetes"])
        #expect(DictionaryCorrector.learned(inserted: "ask kubernetis", after: "ask Kubernetes", known: ["Kubernetes"]) == [])
        #expect(DictionaryCorrector.learned(inserted: "same words", after: "same words", known: []) == [])
    }
}
