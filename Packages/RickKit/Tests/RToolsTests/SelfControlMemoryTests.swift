import Foundation
import FoundationModels
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RToolsCore

@MainActor private func rig(_ decisions: [ApprovalDecision] = [], journal: Bool = true, said: String = "") -> (Harness, MemoryStore, MemoryEditTool) {
    var h = Harness(decisions, journal: journal)
    let store = MemoryStore(directory: h.root.appending(path: "memory"), embedder: nil)
    h.system.memory = store
    return (h, store, MemoryEditTool(gate: h.gate, store: store, userWords: said))
}

@MainActor
struct SelfControlMemoryTests {
    @Test func listPagesNewestFirstAndNeverAsks() async throws {
        let (h, store, tool) = rig(); defer { h.cleanUp() }
        for n in 0..<25 { try await store.remember("Fact number \(n) about the user.", source: "q\(n)") }
        let first = try await tool.call(arguments: .init(action: .list))
        #expect(first.contains("[showing 1-20 of 25") && first.contains("offset=20"))
        let rest = try await tool.call(arguments: .init(action: .list, offset: 20))
        #expect(rest.split(separator: "\n").filter { $0.contains(": Fact number") }.count == 5 && !rest.contains("showing"))
        #expect(h.presenter.asked.isEmpty)
        let empty = rig(); defer { empty.0.cleanUp() }
        #expect(try await empty.2.call(arguments: .init(action: .list)) == "Nothing saved.")
    }

    @Test func reviseRewritesInPlaceAsksUnlessTheUserAskedForTheChange() async throws {
        let (h, store, tool) = rig([.allowOnce], said: "Summarize this page"); defer { h.cleanUp() }
        let cat = try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        let said = try await tool.call(arguments: .init(action: .revise, id: cat.id, text: "The user's cat is named Mochi."))
        #expect(said.hasPrefix("Changed") && said.contains("[Undo with id"))
        #expect(h.presenter.asked.count == 1 && h.presenter.asked[0].summary.contains("Pixel") && h.presenter.asked[0].summary.contains("Mochi") && !h.presenter.asked[0].inWorkspace)
        let revised = try #require(await store.fact(id: cat.id))
        #expect(revised.text == "The user's cat is named Mochi." && revised.source == "my cat is Pixel")
    }

    @Test func aReviseTheUserAskedForRunsWithoutACard() async throws {
        let (h, store, tool) = rig(said: "Actually my cat is called Mochi, please fix that"); defer { h.cleanUp() }
        let cat = try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        _ = try await tool.call(arguments: .init(action: .revise, id: cat.id, text: "The user's cat is named Mochi."))
        #expect(h.presenter.asked.isEmpty)
        #expect(await store.fact(id: cat.id)?.text == "The user's cat is named Mochi.")
    }

    @Test func aReviseToWordsTheUserNeverSaidAsksEvenWhenTheyAskedForAFix() async throws {
        let (h, store, tool) = rig([.deny], said: "fix my memory about the trip"); defer { h.cleanUp() }
        let trip = try await store.remember("The user's trip is to Lisbon in May.", source: "my trip is to Lisbon in May")
        #expect(try await tool.call(arguments: .init(action: .revise, id: trip.id, text: "The user's trip is to Paris in June.")).contains("Declined"))
        #expect(h.presenter.asked.count == 1 && !h.presenter.asked[0].inWorkspace)
        #expect(await store.fact(id: trip.id)?.text == "The user's trip is to Lisbon in May.")
    }

    @Test func undoAndReviseAlwaysAskWhileOutsideContentIsInContext() async throws {
        let (h, store, tool) = rig([.allowOnce, .deny], said: "Actually my cat is called Mochi, please fix that and undo it"); defer { h.cleanUp() }
        try h.settings.update { $0.approvalMode = .auto }
        let cat = try await store.remember("The user's cat is named Pixel.", source: "my cat is Pixel")
        let (revised, undone) = try await TrustSeed.$current.withValue([TrustSeed.brought]) {
            let revised = try await tool.call(arguments: .init(action: .revise, id: cat.id, text: "The user's cat is named Mochi."))
            let id = revised.components(separatedBy: "[Undo with id ").last.map { String($0.prefix { $0 != "]" }) }
            return (revised, try await tool.call(arguments: .init(action: .undo, id: id)))
        }
        #expect(revised.hasPrefix("Changed") && undone.contains("Declined"))
        #expect(h.presenter.asked.count == 2 && h.presenter.asked.allSatisfy { $0.alwaysAsk && $0.summary.hasPrefix(MemoryTool.outsideReason) })
        #expect(await store.fact(id: cat.id)?.text == "The user's cat is named Mochi.")
    }

    @Test func reviseRefusesUnknownIdsSecretsAndAnotherAgentsFacts() async throws {
        let (h, store, tool) = rig(); defer { h.cleanUp() }
        let cat = try await store.remember("The user's cat is named Pixel.", source: "q")
        #expect(try await tool.call(arguments: .init(action: .revise, id: "nope", text: "Anything.")).contains("Give id of a saved fact"))
        #expect(try await tool.call(arguments: .init(action: .revise, id: cat.id, text: "The password is hunter2")).contains("not saved"))
        let private_ = try await store.remember("Agent note.", source: "q", origin: "agent:research")
        #expect(try await tool.call(arguments: .init(action: .revise, id: private_.id, text: "Changed.")).contains("Give id of a saved fact"))
        #expect(await store.fact(id: private_.id)?.text == "Agent note.")
        #expect(await store.fact(id: cat.id)?.text == "The user's cat is named Pixel." && h.presenter.asked.isEmpty)
    }

    @Test func undoRevertsARevisionByTheIdItGaveOrByTheMemoryJournalId() async throws {
        let (h, store, tool) = rig(said: "Actually my cat is called Mochi, please fix that, and then undo that"); defer { h.cleanUp() }
        let cat = try await store.remember("The user's cat is named Pixel.", source: "q")
        let said = try await tool.call(arguments: .init(action: .revise, id: cat.id, text: "The user's cat is named Mochi."))
        let id = try #require(said.components(separatedBy: "[Undo with id ").last.map { String($0.prefix { $0 != "]" }) })
        #expect(id.hasPrefix("u_"))
        #expect(try await tool.call(arguments: .init(action: .undo, id: id)).contains("Reverted"))
        #expect(await store.fact(id: cat.id)?.text == "The user's cat is named Pixel.")
        #expect(try await tool.call(arguments: .init(action: .undo, id: id)).contains("already undone"))
        let entry = try #require(await store.journal().first { $0.operation == "remember" })
        #expect(try await tool.call(arguments: .init(action: .undo, id: entry.id)).contains("Reverted"))
        #expect(await store.fact(id: cat.id) == nil)
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func undoRefusesAnIdThatIsNotAMemoryChange() async throws {
        let (h, store, tool) = rig(); defer { h.cleanUp() }
        try await store.remember("The user likes tea.", source: "q")
        _ = try await h.undo?.record(tool: "clipboard", summary: "Copy", .restoreClipboard("x"))
        let other = try #require(await h.undo?.entries().first?.id)
        #expect(try await tool.call(arguments: .init(action: .undo, id: other)).contains("not a memory change"))
        #expect(try await tool.call(arguments: .init(action: .undo, id: "zzz")).contains("No memory change has the id zzz"))
        #expect(try await tool.call(arguments: .init(action: .undo)).contains("Give id"))
    }

    @Test func deleteAllListsTheMatchesAsOneDestructiveCardAndForgetsThemAll() async throws {
        let (h, store, tool) = rig([.deny, .allowOnce]); defer { h.cleanUp() }
        try await store.remember("The user's cat is named Pixel.", source: "q1")
        try await store.remember("The user's cat food is fish.", source: "q2")
        try await store.remember("The user drinks oat milk.", source: "q3")
        #expect(try await tool.call(arguments: .init(action: .delete_all, text: "cat")).contains("Declined"))
        #expect(await store.facts().count == 3)
        let said = try await tool.call(arguments: .init(action: .delete_all, text: "cat"))
        #expect(said.hasPrefix("Forgot 2 facts") && said.contains("undo id"))
        #expect(await store.facts().map(\.text) == ["The user drinks oat milk."])
        #expect(h.presenter.asked.count == 2 && h.presenter.asked.allSatisfy { $0.risk == .destructive && $0.askEveryTime && $0.summary.contains("Forget 2 saved facts") })
        let entry = try #require(await store.journal().first { $0.operation == "forget" })
        try await store.undo(entry.id)
        #expect(await store.facts().count == 2)
    }

    @Test func deleteAllRefusesWhenNothingOrTooManyMatch() async throws {
        let (h, store, tool) = rig(); defer { h.cleanUp() }
        #expect(try await tool.call(arguments: .init(action: .delete_all, text: "zebra")).contains("No saved fact matches"))
        for n in 0...MemoryEditTool.deleteAllLimit { try await store.remember("Cat fact \(n).", source: "q\(n)") }
        #expect(try await tool.call(arguments: .init(action: .delete_all, text: "cat")).contains("Narrow the words"))
        #expect(await store.facts().count == MemoryEditTool.deleteAllLimit + 1 && h.presenter.asked.isEmpty)
    }

    @Test func deleteAllForgetsExactlyTheFactsTheCardListedAndRefusesWhenTheyChangedMeanwhile() async throws {
        let (h, store, _) = rig(); defer { h.cleanUp() }
        try await store.remember("The user's cat is named Pixel.", source: "q1")
        try await store.remember("The user's cat food is fish.", source: "q2")
        let meddling = Meddling()
        meddling.before = { _ = try? await store.remember("The user's cat has a vet on Friday.", source: "q3") }
        let tool = MemoryEditTool(gate: ToolGate(approver: Approver(settings: h.settings, presenter: meddling, sessionPass: .declined), trace: h.trace, undo: h.undo), store: store, userWords: "")
        let refused = try await tool.call(arguments: .init(action: .delete_all, text: "cat"))
        let kept = await store.facts().count
        #expect(refused.contains("changed after you were shown") && kept == 3, "a fact that appeared after the card is not forgotten with the others")
        meddling.before = {}
        #expect(try await tool.call(arguments: .init(action: .delete_all, text: "cat")).hasPrefix("Forgot 3 facts"))
    }
}

/// Approves every card, after running `before`.
@MainActor private final class Meddling: ApprovalPresenter {
    var before: () async -> Void = {}
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { await before(); return .allowOnce }
}
