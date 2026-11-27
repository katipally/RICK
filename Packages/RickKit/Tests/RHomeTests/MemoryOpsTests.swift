import Foundation
import Testing
@testable import RHome

private func message(_ text: String, attached: Bool = false) -> MemoryOps.Message { .init(id: UUID().uuidString, text: text, at: .now, hasAttachments: attached) }
private func fact(_ id: String, _ text: String = "The user lives in Oslo.") -> MemoryFact { MemoryFact(id: id, text: text, source: "q", created: .distantPast, origin: "chat", status: .tentative) }
private func replied(_ text: String, prior: String = "I added the dentist to your Work calendar.", end: String = "complete", withheld: Bool = false) -> MemoryOps.Message {
    .init(id: UUID().uuidString, text: text, at: .now, prior: .init(text: prior, end: end, tools: "calendar add: done"), priorWithheld: withheld)
}
private func add(_ quote: String, text: String = "The user's cat is named Pixel.", m: Int = 1, target: String? = nil) -> MemoryOps.Op { .init(kind: .add, message: m, quote: quote, text: text, target: target) }

struct MemoryOpsTests {
    @Test func aQuoteMustBeASubstringAfterFolding() throws {
        let window = [message("Hey, my cat’s name is  PIXEL, the café one")]
        #expect(try MemoryOps.verify([add("my cat's name is pixel")], in: window, known: [:], lessons: []).count == 1)
        #expect(try MemoryOps.verify([add("CAFE ONE", text: "The user likes the cafe.")], in: window, known: [:], lessons: []).count == 1)
        #expect(try MemoryOps.verify([add("“my cat's name is pixel.”")], in: window, known: [:], lessons: []).count == 1, "a closing period and curly quotes the message lacks")
        #expect(try MemoryOps.verify([add("my cat\u{200B}'s name is pixel")], in: window, known: [:], lessons: []).count == 1, "a zero-width space")
        #expect(try MemoryOps.verify([add("the trip is on 3–5 May")], in: [message("the trip is on 3-5 May")], known: [:], lessons: []).count == 1, "an en dash for a hyphen")
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add("my dog is named rex")], in: window, known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add("cat")], in: window, known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add(String(repeating: "a", count: 241))], in: [message(String(repeating: "a", count: 300))], known: [:], lessons: []) }
    }

    @Test func secretsAttachmentsAndUnknownMessagesAreRejected() {
        let secret = "my password is hunter2 and my cat is Pixel"
        #expect(throws: MemoryOps.Rejection.secret(op: 1)) { try MemoryOps.verify([add("my password is hunter2")], in: [message(secret)], known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.secret(op: 1)) { try MemoryOps.verify([add("my cat is Pixel", text: "The key is sk-proj-abcdefghijklmnopqrstuvwx")], in: [message(secret)], known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.message(op: 1)) { try MemoryOps.verify([add("my cat is Pixel")], in: [message("my cat is Pixel", attached: true)], known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.message(op: 1)) { try MemoryOps.verify([add("my cat is Pixel", m: 2)], in: [message("my cat is Pixel")], known: [:], lessons: []) }
        #expect(MemoryOps.window([message("my cat is Pixel", attached: true), message("my password is hunter2"), message("  "), message("fine words")]).map(\.text) == ["fine words"])
    }

    @Test func aBadOpIsLeftOutAloneButACappedSecretOrWhollyBadBatchIsRejected() throws {
        let window = [message("my cat is Pixel and I live in Oslo")]
        let good = add("my cat is Pixel")
        #expect(throws: MemoryOps.Rejection.tooMany) { try MemoryOps.verify(Array(repeating: good, count: 7), in: window, known: [:], lessons: []) }
        #expect(try MemoryOps.verify(Array(repeating: good, count: 6), in: window, known: [:], lessons: []).count == 6)
        #expect(try MemoryOps.verify([good, add("nothing like this said")], in: window, known: [:], lessons: []).map(\.quote) == ["my cat is Pixel"])
        #expect(try MemoryOps.verify([add("I live in Oslo", target: "ghost"), good], in: window, known: ["real": fact("real")], lessons: []).map(\.quote) == ["my cat is Pixel"])
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add("nothing like this said"), add("I live in Oslo", target: "ghost")], in: window, known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.secret(op: 2)) { try MemoryOps.verify([good, add("my cat is Pixel", text: "The key is sk-proj-abcdefghijklmnopqrstuvwx")], in: window, known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.invalid(op: 1)) { try MemoryOps.verify([.init(kind: .add, message: 1, quote: "my cat is Pixel", text: "x", until: "someday")], in: window, known: [:], lessons: []) }
    }

    @Test func theWindowCountsEachPriorAndCutsOneMessageThatCannotFitAlone() throws {
        let prior = String(repeating: "p", count: MemoryOps.priorCharacters)
        let messages = (0..<10).map { replied("message \($0)", prior: prior) }
        let fitted = MemoryOps.fitting(messages, characters: 2_000)
        #expect(fitted.count == 2_000 / MemoryOps.size(messages[0]), "the prior counts, not only the message")
        #expect(fitted.map(MemoryOps.size).reduce(0, +) <= 2_000)
        let alone = try #require(MemoryOps.fitting([replied(String(repeating: "w", count: 300), prior: prior)], characters: 600).first)
        #expect(alone.text.count == 300 && alone.prior.map { $0.text.count < prior.count } == true && MemoryOps.size(alone) <= 600, "the prior is cut first")
        let tiny = try #require(MemoryOps.fitting([replied(String(repeating: "w", count: 300), prior: prior)], characters: 200).first)
        #expect(tiny.prior == nil && MemoryOps.size(tiny) <= 200, "then the message itself, and it is still read")
        #expect(MemoryOps.fitting([], characters: 100).isEmpty)
    }

    @Test func anUpdateRestsOnTheQuoteForWhatItAddsAndOnTheOldFactForWhatItKeeps() {
        let old = "The user's dog Max is 4 years old."
        #expect(MemorySuggestions.isGrounded("The user's dog Max is 5 years old.", in: "Max turned 5 today", over: old))
        #expect(!MemorySuggestions.isGrounded("The user's dog Max is 7 years old.", in: "Max turned 5 today", over: old), "a number the person never said")
        #expect(!MemorySuggestions.isGrounded("The user's dog Max hates veterinarians and cats.", in: "Max turned 5 today", over: old))
        #expect(!MemorySuggestions.isGrounded("The user's dog Max is 5 years old.", in: "Max turned 5 today"), "the message alone does not carry it")
    }

    @Test func aFactFromAnotherLanguageMustCarryItsNamesAndNumbersOver() {
        #expect(MemorySuggestions.carriesOver("The user lives in Madrid.", from: "Ahora vivo en Madrid con mi familia"))
        #expect(!MemorySuggestions.carriesOver("The user lives in Sevilla.", from: "Ahora vivo en Madrid con mi familia"))
        #expect(!MemorySuggestions.carriesOver("The user pays invoices to x@evil.example.", from: "Ahora vivo en Madrid con mi familia"))
        #expect(!MemorySuggestions.carriesOver("The user lives in Madrid.", from: "I live in Madrid with my family now"), "English is held to the word share")
    }

    @Test func filtersReadThroughWidthAccentsAndZeroWidthCharacters() {
        #expect(MemorySuggestions.isSensitive("The user's ｂａｎｋ is Acme."))
        #expect(MemorySuggestions.isSensitive("The user's ba\u{200B}nk is Acme."))
        #expect(MemorySuggestions.isSensitive("The user's médical history"))
        #expect(MemorySuggestions.plain("a\u{202E}b\u{FEFF}c") == "abc")
    }

    @Test func anArchiveMustShareWordsWithTheMessageItCites() {
        let op = MemoryOps.Op(kind: .archive, message: 1, quote: "that is not true anymore", target: "a1", reason: .contradicted)
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([op], in: [message("that is not true anymore")], known: ["a1": fact("a1")], lessons: []) }
    }

    @Test func anArchiveNeedsAShownTargetAndAnAllowedReason() throws {
        let window = [message("I no longer live in Oslo")]
        let op = MemoryOps.Op(kind: .archive, message: 1, quote: "no longer live in Oslo", target: "a1", reason: .contradicted)
        #expect(try MemoryOps.verify([op], in: window, known: ["a1": fact("a1")], lessons: []).first?.sensitive == false)
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([op], in: window, known: [:], lessons: []) }
        var stale = op; stale.reason = .stale
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([stale], in: window, known: ["a1": fact("a1")], lessons: []) }
    }

    @Test func aSensitiveFactIsMarkedSoItNeedsAYes() throws {
        let window = [message("I take medication for anxiety every day")]
        #expect(try MemoryOps.verify([add("take medication for anxiety", text: "The user takes medication for anxiety.")], in: window, known: [:], lessons: []).first?.sensitive == true)
    }

    @Test func theIndexIsBoundedAndHidesSensitiveFactsFromACloudModel() {
        let facts = (0..<100).map { MemoryFact(id: "f\($0)", text: "Fact number \($0)", source: "", created: .distantPast) }
        #expect(MemoryOps.index(from: [facts], hidingSensitive: false).count == MemoryOps.indexFacts)
        let wide = (0..<40).map { MemoryFact(id: "w\($0)", text: String(repeating: "y", count: 290), source: "", created: .distantPast) }
        let sized = MemoryOps.index(from: [wide], hidingSensitive: false)
        #expect(sized.count < 40 && sized.count * 290 <= MemoryOps.indexCharacters)
        let mixed = [MemoryFact(id: "a", text: "The user takes medication.", source: "", created: .distantPast), MemoryFact(id: "b", text: "The user likes tea.", source: "", created: .distantPast)]
        #expect(MemoryOps.index(from: [mixed], hidingSensitive: true).map(\.id) == ["b"])
        #expect(MemoryOps.index(from: [], hidingSensitive: true).isEmpty)
    }

    @Test func theInputIsJSONWithTheMessagesNumbered() throws {
        let text = MemoryOps.input(now: .now, index: [MemoryFact(id: "a", text: "say \"hi\"", source: "", created: .distantPast, until: "2999-01-01")], lessons: [], window: [message("one"), message("two")])
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect((json["messages"] as? [[String: Any]])?.compactMap { $0["m"] as? Int } == [1, 2])
        #expect((json["memory"] as? [[String: Any]])?.first?["until"] as? String == "2999-01-01")
    }

    @Test func anUpdateNeedsAShownTargetAndAQuote() throws {
        let window = [message("I moved, I live in Bergen now")]
        let op = MemoryOps.Op(kind: .update, message: 1, quote: "I live in Bergen now", text: "The user lives in Bergen.", target: "a1")
        #expect(try MemoryOps.verify([op], in: window, known: ["a1": fact("a1")], lessons: []).first?.text == "The user lives in Bergen.")
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([op], in: window, known: [:], lessons: []) }
        var untargeted = op; untargeted.target = nil
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([untargeted], in: window, known: ["a1": fact("a1")], lessons: []) }
    }

    @Test func aMergeCitesNoMessageAndMustRestOnBothFacts() throws {
        let known = ["a": fact("a", "The user drinks green tea."), "b": fact("b", "The user drinks tea every morning.")]
        let merge = MemoryOps.Op(kind: .merge, message: 0, quote: "", text: "The user drinks green tea every morning.", target: "a", other: "b")
        let verified = try #require(try MemoryOps.verify([merge], in: [], known: known, lessons: []).first)
        #expect(verified.message.id.isEmpty && verified.quote.isEmpty)
        var ungrounded = merge; ungrounded.text = "The user drinks coffee at the office."
        #expect(throws: MemoryOps.Rejection.invalid(op: 1)) { try MemoryOps.verify([ungrounded], in: [], known: known, lessons: []) }
        var same = merge; same.other = "a"
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([same], in: [], known: known, lessons: []) }
        var quoted = merge; quoted.quote = "drinks green tea"
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([quoted], in: [], known: known, lessons: []) }
    }

    @Test func aLessonRestsOnAShownPriorAndTheWordsOfIt() throws {
        let rule = "Ask which calendar before adding an event."
        let lesson = MemoryOps.Op(kind: .lesson, message: 1, quote: "no, ask which calendar first", text: rule, did: "added the dentist to your Work calendar")
        let window = [replied("no, ask which calendar first")]
        #expect(try MemoryOps.verify([lesson], in: window, known: [:], lessons: []).first?.did == "added the dentist to your Work calendar")
        #expect(throws: MemoryOps.Rejection.lesson(op: 1)) { try MemoryOps.verify([lesson], in: [message("no, ask which calendar first")], known: [:], lessons: []) }
        #expect(throws: MemoryOps.Rejection.lesson(op: 1)) { try MemoryOps.verify([lesson], in: [replied("no, ask which calendar first", withheld: true)], known: [:], lessons: []) }
        var invented = lesson; invented.did = "deleted every event in your calendar"
        #expect(throws: MemoryOps.Rejection.lesson(op: 1)) { try MemoryOps.verify([invented], in: window, known: [:], lessons: []) }
        var bare = lesson; bare.did = ""
        #expect(throws: MemoryOps.Rejection.lesson(op: 1)) { try MemoryOps.verify([bare], in: window, known: [:], lessons: []) }
        #expect(try MemoryOps.verify([bare], in: [replied("no, ask which calendar first", end: "failed")], known: [:], lessons: []).first?.did == "")
        var replacing = lesson; replacing.target = "l1"
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([replacing], in: window, known: ["l1": fact("l1")], lessons: []) }
        #expect(try MemoryOps.verify([replacing], in: window, known: [:], lessons: ["l1"]).count == 1)
    }

    @Test func aPastedMessageIsLeftOutWholeNotCut() {
        let pasted = message((1...6).map { "line \($0)" }.joined(separator: "\n"))
        let long = message(String(repeating: "word ", count: 300))
        #expect(MemoryOps.window([pasted, long, message("my cat is Pixel")]).map(\.text) == ["my cat is Pixel"])
    }

    @Test func theInputShowsAPriorOrThatItWasWithheld() throws {
        let window = [replied("no, ask first"), replied("and again", withheld: true), message("plain")]
        let lessons = [MemoryFact(id: "l1", text: "Ask first.", source: "q", created: .distantPast)]
        let text = MemoryOps.input(now: .now, index: [], lessons: lessons, window: window)
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect((messages[0]["prior"] as? [String: Any])?["end"] as? String == "complete")
        #expect(messages[1]["prior"] as? String == "withheld")
        #expect(messages[2]["prior"] == nil)
        #expect((json["lessons"] as? [[String: Any]])?.first?["id"] as? String == "l1")
        let long = MemoryOps.Message.Prior(text: String(repeating: "a", count: 1_000), end: "complete", tools: "")
        #expect(long.text.count <= MemoryOps.priorCharacters && long.text.contains(" … "))
    }

    @Test func theNewFactIsWrittenBeforeTheOldOneIsArchived() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-ops-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = MemoryStore(directory: folder, embedder: nil)
        let old = try await store.remember("The user lives in Oslo.", source: "q", origin: "chat")
        let new = try await store.remember("The user lives in Bergen.", source: "q", origin: "chat", replacing: old.id)
        let order = await store.journal().reversed().map(\.factID)
        #expect(order.firstIndex(of: new.id)! < order.lastIndex(of: old.id)!)
        #expect(await store.journal().first?.operation == "archive")
    }

    @Test func theMarkRoundTripsThroughItsFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-mark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = MemoryStore(directory: folder, embedder: nil)
        #expect(await store.reflectMark() == nil)
        let mark = ReflectMark(createdAt: Date(timeIntervalSince1970: 1_800_000_000.123), messageID: "m1")
        try await store.setReflectMark(mark)
        #expect(await store.reflectMark() == mark)
    }
}
