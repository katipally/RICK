import Foundation
import Testing
@testable import RHome

struct LessonsTests {
    @Test func correctionsPassThePrefilterAndOrdinaryMessagesDoNot() {
        #expect(Lessons.mayCorrect("No, I meant the work calendar"))
        #expect(Lessons.mayCorrect("Next time ask before you send it"))
        #expect(!Lessons.mayCorrect("What's the weather in Oslo?"))
        #expect(!Lessons.mayCorrect(String(repeating: "no ", count: 400)))
    }

    @Test func aLessonMustRestOnTheUsersWords() {
        let words = "Next time ask which calendar before adding an event"
        #expect(Lessons.vet("Ask which calendar before adding an event.", from: words) != nil)
        #expect(Lessons.vet("Always book flights in economy class.", from: words) == nil)
    }

    @Test func sensitiveCategoriesAreNeverSavedWithoutAsking() {
        #expect(MemorySuggestions.isSensitive("The user takes medication for anxiety."))
        #expect(MemorySuggestions.isSensitive("The user earns a salary of $90,000."))
        #expect(MemorySuggestions.isSensitive("The user lives in Austin."))
        #expect(!MemorySuggestions.isSensitive("The user's cat is called Pixel."))
    }

    @Test func recallSkipsWhatTheSnapshotShowsAndAddsWhatWasSavedSince() async throws {
        let store = MemoryStore(directory: FileManager.default.temporaryDirectory.appending(path: "recall-" + UUID().uuidString), embedder: nil)
        let cat = try await store.remember("The user's cat is called Pixel.", source: "my cat is Pixel")
        let tea = try await store.remember("The user drinks green tea.", source: "i drink green tea", origin: "chat")
        let shown = "header\n- The user's cat is called Pixel."
        let found = await store.recall(matching: "cat", shown: shown, since: .now.addingTimeInterval(-60), characters: 500)
        #expect(!found.contains { $0.id == cat.id })
        #expect(found.map(\.id) == [tea.id])
        #expect(await store.learned(since: .now.addingTimeInterval(-60)).map(\.id) == [tea.id])
    }
}
