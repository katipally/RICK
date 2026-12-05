import Foundation
import Testing
@testable import RHome

struct MemoryCaptureTests {
    @Test func theOwnersExplicitAsksAreCaught() {
        #expect(MemoryCapture.ask(in: "Remember that my sister is Mia") == .remember("my sister is Mia"))
        #expect(MemoryCapture.ask(in: "rick, please keep in mind I'm vegetarian.") == .remember("I'm vegetarian"))
        #expect(MemoryCapture.ask(in: "From now on, answer in Spanish") == .rule("answer in Spanish"))
        #expect(MemoryCapture.ask(in: "call me Sam") == .name("Sam"))
        #expect(MemoryCapture.ask(in: "forget about my old address") == .forget("my old address"))
    }

    @Test func remindersQuestionsCallsAndABareForgetAreNotMemory() {
        for words in ["remember to buy milk", "remember when we met?", "do you remember my sister?", "call me back later", "call me at 5", "forget it", "forget that",
                      "remember that\nand this", "what should I remember", ""] {
            #expect(MemoryCapture.ask(in: words) == nil, "\(words)")
        }
    }

    @Test func aRememberedSentenceIsAboutTheUser() {
        #expect(MemoryCapture.aboutTheUser("my sister is Mia") == "The user's sister is Mia.")
        #expect(MemoryCapture.aboutTheUser("I'm vegetarian") == "The user is vegetarian.")
        #expect(MemoryCapture.aboutTheUser("I am allergic to cats!") == "The user is allergic to cats!")
    }

    @Test func applyingSavesConfirmedWithTheWordsAsTheQuoteAndForgetsOnlyAClearMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rick-capture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = MemoryStore(directory: directory, embedder: nil)
        let writer = MemoryWriter(path: .tool, messageID: "m1", surface: "notch")
        let line = await MemoryCapture.apply("Remember that my sister is Mia", to: memory, writer: writer, device: "Mac")
        #expect(line?.contains("The user's sister is Mia.") == true)
        let saved = try #require(await memory.facts().first)
        #expect(saved.status == .confirmed && saved.source == "Remember that my sister is Mia" && saved.writer?.messageID == "m1" && saved.provenance == .learned)
        #expect(await MemoryCapture.apply("call me Sam", to: memory, writer: writer, device: "Mac") != nil)
        #expect(await memory.profileLines().contains("Call me: Sam"))
        #expect(await MemoryCapture.apply("forget about my cousin", to: memory, writer: writer, device: "Mac") == nil, "nothing clearly matches, so the model asks")
        #expect(await MemoryCapture.apply("forget my sister is Mia", to: memory, writer: writer, device: "Mac")?.contains("forgot") == true)
        #expect(await memory.facts().isEmpty)
        #expect(await MemoryCapture.apply("what time is it", to: memory, writer: writer, device: "Mac") == nil)
    }
}
