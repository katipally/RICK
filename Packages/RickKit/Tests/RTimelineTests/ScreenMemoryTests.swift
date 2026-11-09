import Foundation
import RHome
import Testing
@testable import RTimeline

private let seen = Date(timeIntervalSince1970: 1_800_000_000)

private func item(_ id: String, _ text: String, quote: String? = nil, kind: DigestItem.Kind = .person, confidence: Double = 0.8, frame: Int64? = 7) -> DigestItem {
    DigestItem(id: id, kind: kind, text: text, quote: quote ?? text, confidence: confidence, segmentID: 1, frameID: frame, bundleID: "com.example.notes", appName: "Notes", time: seen)
}

private func candidate(_ id: String, _ text: String) -> ScreenMemoryCandidate {
    ScreenMemoryCandidate(id: id, text: text, quote: text, bundleID: "com.example.notes", appName: "Notes", time: seen, frameID: 7)
}

private func folder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("screen-memory-\(UUID().uuidString)", isDirectory: true)
}

/// A producer over an in-memory inbox, a memory folder and a nudge center whose switches a test flips.
@MainActor
private final class Rig {
    var settings = ProactiveSettings()
    let directory = folder()
    let memory: MemoryStore
    let inbox: ScreenMemoryInbox
    private(set) var center: ProactiveCenter!
    private(set) var producer: ScreenMemoryProducer!
    var opened = 0

    init(rewrite: @escaping @Sendable (String) async -> String? = { _ in nil }) {
        memory = MemoryStore(directory: directory.appendingPathComponent("memory"), embedder: nil)
        inbox = ScreenMemoryInbox(url: directory.appendingPathComponent("screen-memory.json"), memory: memory)
        center = ProactiveCenter(home: nil, settings: { [unowned self] in settings })
        producer = ScreenMemoryProducer(inbox: inbox, proactive: center, memory: memory, isOn: { [unowned self] in settings.enabled && settings.screenMemory },
                                        open: { [unowned self] in opened += 1 }, rewrite: rewrite)
    }
}

// MARK: - Candidates

@MainActor @Test func onlyDurableKindsAboveTheConfidenceFloorAreOffered() async {
    let rig = Rig()
    await rig.producer.consider([
        item("a", "Sam Lee is the design lead at Acme"),
        item("b", "Project Falcon is the new billing rewrite", kind: .project),
        item("c", "The team prefers dark mode in every editor", kind: .other),
        item("d", "Send the budget deck by Friday", kind: .deadline),
        item("e", "I will reply to Alex tomorrow", kind: .promise),
        item("f", "Still waiting on the vendor reply", kind: .openLoop),
        item("g", "Build failed with exit code 2", kind: .error),
        item("h", "Jo Park is the product manager at Acme", confidence: 0.59)
    ])
    #expect(rig.inbox.pending.map(\.id) == ["a", "b", "c"])
    #expect(rig.inbox.pending[0].frameID == 7 && rig.inbox.pending[0].appName == "Notes" && rig.inbox.pending[0].time == seen)
}

@MainActor @Test func aSecretIsDroppedWhetherItIsTheTextOrTheQuote() async {
    let rig = Rig()
    await rig.producer.consider([
        item("a", "The deploy key is sk-proj-abcdefghijklmnopqrstuvwx"),
        item("b", "Sam Lee is the design lead at Acme", quote: "Sam Lee design lead password: hunter2abc"),
        item("c", "Sam Lee is the design lead at Acme")
    ])
    #expect(rig.inbox.pending.map(\.id) == ["c"])
}

@MainActor @Test func aFactAlreadyInMemoryIsNotOffered() async throws {
    let rig = Rig()
    try await rig.memory.remember("Sam Lee is the design lead at Acme", source: "told Rick")
    await rig.producer.consider([
        item("a", "Sam Lee is the design lead"),
        item("b", "Priya Rao leads the data team at Acme")
    ])
    #expect(rig.inbox.pending.map(\.id) == ["b"])
}

@MainActor @Test func aTextTheQuoteDoesNotSupportIsDropped() async {
    let rig = Rig()
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme", quote: "Weekly sync notes, lunch menu")])
    #expect(rig.inbox.pending.isEmpty)
}

@MainActor @Test func aLongItemIsShortenedOnlyByAGroundedRewrite() async {
    let long = "Priya Rao leads the data team at Acme and she also owns the weekly reporting dashboard that the finance group reads every Monday morning before the planning meeting starts"
    let grounded = Rig(rewrite: { _ in "Priya Rao leads the data team at Acme" })
    await grounded.producer.consider([item("a", long)])
    #expect(grounded.inbox.pending.map(\.text) == ["Priya Rao leads the data team at Acme"])

    let invented = Rig(rewrite: { _ in "Priya Rao quit and moved to Lisbon" })
    await invented.producer.consider([item("a", long)])
    #expect(invented.inbox.pending.map(\.text) == [long])

    let silent = Rig()
    await silent.producer.consider([item("a", long + String(repeating: " and more", count: 20))])
    #expect(silent.inbox.pending.isEmpty)
}

@MainActor @Test func aShortItemNeverWakesTheRewriter() async {
    let calls = LockedCount()
    let rig = Rig(rewrite: { _ in calls.bump(); return nil })
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(calls.value == 0 && rig.inbox.pending.count == 1)
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

// MARK: - The list

@MainActor @Test func dismissedAndSavedSuggestionsNeverComeBackEvenAfterARelaunch() async throws {
    let rig = Rig()
    let url = rig.directory.appendingPathComponent("screen-memory.json")
    rig.inbox.add([candidate("a", "Sam Lee is the design lead"), candidate("b", "Project Falcon is the billing rewrite"), candidate("c", "Jo Park manages the Acme account")])
    rig.inbox.dismiss(rig.inbox.pending[0])
    #expect(await rig.inbox.save(rig.inbox.pending[0]))

    let reopened = ScreenMemoryInbox(url: url, memory: rig.memory)
    #expect(reopened.pending.map(\.id) == ["c"])
    #expect(reopened.knows(id: "a", text: "anything else"))
    #expect(reopened.knows(id: "zzz", text: "  SAM lee is the design LEAD! "))
    #expect(reopened.knows(id: "b", text: "x"))
    #expect(reopened.add([candidate("a2", "sam lee is the design lead."), candidate("c2", "Jo Park manages the Acme account"), candidate("b", "other words")]) == 0)
    #expect(try Data(contentsOf: url).range(of: Data("design lead".utf8)) == nil, "answered text is kept only as hashes")
}

@MainActor @Test func theSameItemAndTheSameWordingAreAddedOnce() {
    let inbox = ScreenMemoryInbox(url: nil, memory: nil)
    #expect(inbox.add([candidate("a", "Sam Lee is the design lead"), candidate("a", "Different words"), candidate("b", "sam lee is the design lead")]) == 1)
    #expect(inbox.pending.map(\.id) == ["a"])
}

@MainActor @Test func purgeDropsWhatIsHiddenWithoutClosingItAndAnswersOnlyWhenSomethingWentAndPersists() throws {
    let url = folder().appendingPathComponent("screen-memory.json")
    let inbox = ScreenMemoryInbox(url: url, memory: nil)
    let answered = LockedCount()
    inbox.onAnswer = { answered.bump() }
    inbox.add([candidate("a", "Sam Lee is the design lead"), ScreenMemoryCandidate(id: "b", text: "Jo Park manages Acme", quote: "Jo", bundleID: "com.example.vault", appName: "Vault", time: seen, frameID: nil)])
    inbox.purge { $0.bundleID == "com.example.vault" }
    #expect(inbox.pending.map(\.id) == ["a"] && answered.value == 1)
    inbox.purge { $0.bundleID == "com.example.vault" }
    #expect(answered.value == 1)
    #expect(try Data(contentsOf: url).range(of: Data("Jo Park".utf8)) == nil && !inbox.knows(id: "b", text: "Jo Park manages Acme"), "a purged suggestion is neither kept nor closed")
}

@MainActor @Test func theListIsCappedAndDropsTheOldest() {
    let inbox = ScreenMemoryInbox(url: nil, memory: nil)
    inbox.add((0..<ScreenMemoryInbox.pendingLimit + 5).map { candidate("id\($0)", "Fact number \($0) about Acme") })
    #expect(inbox.pending.count == ScreenMemoryInbox.pendingLimit)
    #expect(inbox.pending.first?.id == "id5" && inbox.pending.last?.id == "id\(ScreenMemoryInbox.pendingLimit + 4)")
}

@MainActor @Test func theFileIsOwnerOnlyAndAnEmptyOrDamagedOneIsAnEmptyList() throws {
    let directory = folder()
    let url = directory.appendingPathComponent("screen-memory.json")
    let inbox = ScreenMemoryInbox(url: url, memory: nil)
    #expect(inbox.pending.isEmpty)
    inbox.add([candidate("a", "Sam Lee is the design lead")])
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    try Data("{broken".utf8).write(to: url)
    #expect(ScreenMemoryInbox(url: url, memory: nil).pending.isEmpty)
}

// MARK: - Save

@MainActor @Test func saveWritesTheFactWithTheScreensQuoteAsItsSource() async throws {
    let rig = Rig()
    rig.inbox.add([ScreenMemoryCandidate(id: "a", text: "Sam Lee is the design lead", quote: "Sam Lee, Design Lead", bundleID: "x", appName: "Notes", time: seen, frameID: nil)])
    #expect(await rig.inbox.save(rig.inbox.pending[0]))
    let facts = await rig.memory.facts()
    #expect(facts.map(\.text) == ["Sam Lee is the design lead"] && facts.first?.source == "Sam Lee, Design Lead")
    #expect(rig.inbox.pending.isEmpty && rig.inbox.saves == 1 && rig.inbox.error == nil)
}

@MainActor @Test func saveTakesThePersonsEditAndAnEditThatFailsKeepsTheSuggestion() async {
    let rig = Rig()
    rig.inbox.add([candidate("a", "Sam Lee is the design lead")])
    let original = rig.inbox.pending[0]
    #expect(await rig.inbox.save(original, as: "   ") == false)
    #expect(await rig.inbox.save(original, as: "my password is hunter2") == false)
    #expect(rig.inbox.pending == [original] && rig.inbox.error != nil && rig.inbox.saves == 0)
    #expect(await rig.memory.facts().isEmpty)

    #expect(await rig.inbox.save(original, as: "Sam Lee leads design at Acme"))
    #expect(await rig.memory.facts().map(\.text) == ["Sam Lee leads design at Acme"])
    #expect(rig.inbox.knows(id: "x", text: "Sam Lee is the design lead") && rig.inbox.knows(id: "y", text: "Sam Lee leads design at Acme"))
}

@MainActor @Test func withoutAMemoryStoreNothingIsSaved() async {
    let inbox = ScreenMemoryInbox(url: nil, memory: nil)
    inbox.add([candidate("a", "Sam Lee is the design lead")])
    #expect(await inbox.save(inbox.pending[0]) == false && inbox.pending.count == 1 && inbox.error != nil && !inbox.canSave)
}

// MARK: - The batch suggestion

@MainActor @Test func aBatchIsOneQuietSuggestionForTheBriefAndItsActionOpensTheList() async {
    let rig = Rig()
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme"), item("b", "Project Falcon is the billing rewrite", kind: .project), item("c", "Jo Park manages the Acme account")])
    #expect(rig.center.current == nil && rig.center.queue.isEmpty)
    let held = rig.center.briefQueue
    #expect(held.count == 1)
    let suggestion = held[0]
    #expect(suggestion.kind == .memory && suggestion.audience == .fyi && suggestion.urgency == .low && suggestion.title == "Rick noticed 3 things worth remembering")
    #expect(suggestion.primary?.id == "open" && suggestion.pattern == "screen-memory")
    #expect(!(suggestion.detail ?? "").contains("Sam") && !suggestion.title.contains("Sam"))

    await rig.center.perform("open", on: suggestion.id)
    #expect(rig.opened == 1)
}

@MainActor @Test func moreFindsRefreshTheWaitingSuggestionInsteadOfAddingAnother() async {
    let rig = Rig()
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.center.briefQueue.map(\.title) == ["Rick noticed something worth remembering"])
    await rig.producer.consider([item("b", "Jo Park manages the Acme account"), item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.center.briefQueue.map(\.title) == ["Rick noticed 2 things worth remembering"])
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.center.briefQueue.count == 1 && rig.inbox.pending.count == 2)
}

@MainActor @Test func answeringEverythingWithdrawsTheWaitingSuggestion() async {
    let rig = Rig()
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme"), item("b", "Jo Park manages the Acme account")])
    rig.inbox.dismiss(rig.inbox.pending[0])
    #expect(rig.center.briefQueue.count == 1)
    rig.inbox.dismiss(rig.inbox.pending[0])
    #expect(rig.center.briefQueue.isEmpty)
}

@MainActor @Test func aQuietPassSubmitsNothing() async {
    let rig = Rig()
    await rig.producer.consider([item("a", "Send the budget deck by Friday", kind: .deadline)])
    await rig.producer.consider([])
    #expect(rig.center.briefQueue.isEmpty && rig.inbox.pending.isEmpty)
}

// MARK: - The switch

@MainActor @Test func withScreenMemoryOffNothingIsReadOfferedOrSubmitted() async {
    let rig = Rig()
    rig.settings.screenMemory = false
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.inbox.pending.isEmpty && rig.center.briefQueue.isEmpty)

    rig.settings.screenMemory = true
    rig.settings.enabled = false
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.inbox.pending.isEmpty && rig.center.briefQueue.isEmpty)

    rig.settings.enabled = true
    await rig.producer.consider([item("a", "Sam Lee is the design lead at Acme")])
    #expect(rig.inbox.pending.count == 1 && rig.center.briefQueue.count == 1, "the same item is offered once the switch is back on")
}

@MainActor @Test func theEngineItselfSilencesTheMemoryKindWhenItsSwitchIsOff() {
    var settings = ProactiveSettings()
    settings.screenMemory = false
    let center = ProactiveCenter(home: nil, settings: { settings })
    #expect(center.submit(ScreenMemoryProducer.suggestion(count: 2)).outcome == .silent)
    #expect(center.briefQueue.isEmpty)
}
