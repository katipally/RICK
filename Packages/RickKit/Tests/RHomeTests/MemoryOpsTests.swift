import Foundation
import Testing
@testable import RHome

private func message(_ text: String, attached: Bool = false) -> MemoryOps.Message { .init(id: UUID().uuidString, text: text, at: .now, hasAttachments: attached) }
private func add(_ quote: String, text: String = "The user's cat is named Pixel.", m: Int = 1, target: String? = nil) -> MemoryOps.Op { .init(kind: .add, message: m, quote: quote, text: text, target: target) }

struct MemoryOpsTests {
    @Test func aQuoteMustBeASubstringAfterFolding() throws {
        let window = [message("Hey, my cat’s name is  PIXEL, the café one")]
        #expect(try MemoryOps.verify([add("my cat's name is pixel")], in: window, known: []).count == 1)
        #expect(try MemoryOps.verify([add("CAFE ONE", text: "The user likes the cafe.")], in: window, known: []).count == 1)
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add("my dog is named rex")], in: window, known: []) }
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add("cat")], in: window, known: []) }
        #expect(throws: MemoryOps.Rejection.quote(op: 1)) { try MemoryOps.verify([add(String(repeating: "a", count: 241))], in: [message(String(repeating: "a", count: 300))], known: []) }
    }

    @Test func secretsAttachmentsAndUnknownMessagesAreRejected() {
        let secret = "my password is hunter2 and my cat is Pixel"
        #expect(throws: MemoryOps.Rejection.secret(op: 1)) { try MemoryOps.verify([add("my password is hunter2")], in: [message(secret)], known: []) }
        #expect(throws: MemoryOps.Rejection.secret(op: 1)) { try MemoryOps.verify([add("my cat is Pixel", text: "The key is sk-proj-abcdefghijklmnopqrstuvwx")], in: [message(secret)], known: []) }
        #expect(throws: MemoryOps.Rejection.message(op: 1)) { try MemoryOps.verify([add("my cat is Pixel")], in: [message("my cat is Pixel", attached: true)], known: []) }
        #expect(throws: MemoryOps.Rejection.message(op: 1)) { try MemoryOps.verify([add("my cat is Pixel", m: 2)], in: [message("my cat is Pixel")], known: []) }
        #expect(MemoryOps.window([message("my cat is Pixel", attached: true), message("my password is hunter2"), message("  "), message("fine words")]).map(\.text) == ["fine words"])
    }

    @Test func aBatchOverTheCapOrWithOneBadOpIsRejectedWhole() throws {
        let window = [message("my cat is Pixel and I live in Oslo")]
        let good = add("my cat is Pixel")
        #expect(throws: MemoryOps.Rejection.tooMany) { try MemoryOps.verify(Array(repeating: good, count: 7), in: window, known: []) }
        #expect(try MemoryOps.verify(Array(repeating: good, count: 6), in: window, known: []).count == 6)
        #expect(throws: MemoryOps.Rejection.quote(op: 2)) { try MemoryOps.verify([good, add("nothing like this said")], in: window, known: []) }
        #expect(throws: MemoryOps.Rejection.target(op: 2)) { try MemoryOps.verify([good, add("I live in Oslo", target: "ghost")], in: window, known: ["real"]) }
        #expect(throws: MemoryOps.Rejection.invalid(op: 1)) { try MemoryOps.verify([.init(kind: .add, message: 1, quote: "my cat is Pixel", text: "x", until: "someday")], in: window, known: []) }
    }

    @Test func anArchiveNeedsAShownTargetAndAnAllowedReason() throws {
        let window = [message("I no longer live in Oslo")]
        let op = MemoryOps.Op(kind: .archive, message: 1, quote: "no longer live in Oslo", target: "a1", reason: .contradicted)
        #expect(try MemoryOps.verify([op], in: window, known: ["a1"]).first?.sensitive == false)
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([op], in: window, known: []) }
        var stale = op; stale.reason = .stale
        #expect(throws: MemoryOps.Rejection.target(op: 1)) { try MemoryOps.verify([stale], in: window, known: ["a1"]) }
    }

    @Test func aSensitiveFactIsMarkedSoItNeedsAYes() throws {
        let window = [message("I take medication for anxiety every day")]
        #expect(try MemoryOps.verify([add("take medication for anxiety", text: "The user takes medication for anxiety.")], in: window, known: []).first?.sensitive == true)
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
        let text = MemoryOps.input(now: .now, index: [MemoryFact(id: "a", text: "say \"hi\"", source: "", created: .distantPast, until: "2999-01-01")], window: [message("one"), message("two")])
        let json = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect((json["messages"] as? [[String: Any]])?.compactMap { $0["m"] as? Int } == [1, 2])
        #expect((json["memory"] as? [[String: Any]])?.first?["until"] as? String == "2999-01-01")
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
