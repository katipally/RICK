import Foundation
import Testing
@testable import RChat
@testable import RCore
@testable import RMCP

private func store() -> LearnedRoutes {
    LearnedRoutes(file: FileManager.default.temporaryDirectory.appendingPathComponent("rick-routes-\(UUID().uuidString)/routes.json"))
}

private func plan(app: String = "com.apple.Notes", arguments: String = #"{"action":"click","label":"New Note"}"#, proof: PlanState.Proof = .checked("saw it"), steps: Int = 1) -> PlanState {
    let state = PlanState()
    state.replace((0..<steps).map { number in
        PlanState.Item(step: "Step \(number)", status: .completed, check: PlanCheck(kind: .element, app: app, target: "Note", expected: ""), proof: proof,
                       actions: [.init(tool: "computer", arguments: arguments, app: app)])
    })
    return state
}

private func done(_ state: PlanState) throws -> PlanState.Completion { try #require(state.completion) }

private let ordinary: @Sendable (String) -> Bool = { _ in false }

@Test func aVerifiedPlanIsSavedAndAnUnverifiedOneIsNot() throws {
    let routes = store()
    #expect(routes.save(goal: "make a new note", completion: try done(plan(proof: .unverified("no check"))), isSensitive: ordinary) == nil)
    #expect(routes.all().isEmpty)
    let saved = try #require(routes.save(goal: "make a new note", completion: try done(plan()), isSensitive: ordinary))
    #expect(saved.apps == ["com.apple.notes"] && saved.steps.count == 1 && routes.all() == [saved])
}

@Test func aSensitiveAppIsNeverSaved() throws {
    let routes = store()
    let completion = try done(plan(app: "com.1password.1password"))
    #expect(routes.save(goal: "open my vault", completion: completion, isSensitive: { $0.contains("1password") }) == nil)
    #expect(routes.all().isEmpty)
}

@Test func typedTextAndPrivateValuesAreKeptAsPlaceholders() throws {
    let routes = store()
    let body = #"{"action":"type","text":"Hi, this is the message the user typed","label":"Body","to":"alex@example.com"}"#
    let saved = try #require(routes.save(goal: "write a note", completion: try done(plan(arguments: body)), isSensitive: ordinary))
    let arguments = try #require(saved.steps.first?.calls.first?.arguments)
    #expect(!arguments.contains("Hi, this") && !arguments.contains("alex@") && arguments.contains("Body") && arguments.contains(LearnedRoutes.placeholder))
    let mail = #"{"action":"send","subject":"x","to":"someone"}"#
    let sent = try #require(LearnedRoutes.redacted(mail, tool: "mail"))
    #expect(sent.contains("send") && !sent.contains("someone"))
}

@Test func aCredentialOrAPastedGoalSinksTheRoute() throws {
    let routes = store()
    let secret = try done(plan(arguments: #"{"text":"sk-abcdefghijklmnopqrstuvwxyz123456"}"#))
    #expect(routes.save(goal: "write a note", completion: secret, isSensitive: ordinary) == nil)
    let completion = try done(plan())
    #expect(routes.save(goal: String(repeating: "word ", count: 80), completion: completion, isSensitive: ordinary) == nil)
    #expect(routes.save(goal: "line one\nline two", completion: completion, isSensitive: ordinary) == nil)
}

@Test func theCountIsBoundedAndTheDemotedAreEvictedFirst() throws {
    let routes = store()
    let completion = try done(plan())
    let first = try #require(routes.save(goal: "alpha task one", completion: completion, isSensitive: ordinary))
    routes.finished([first.id], verified: false); routes.finished([first.id], verified: false)
    for number in 0..<(LearnedRoutes.maxRoutes + 5) { routes.save(goal: "distinct\(number) zebra\(number) quux\(number)", completion: completion, isSensitive: ordinary) }
    #expect(routes.all().count == LearnedRoutes.maxRoutes && !routes.all().contains { $0.id == first.id })
}

@Test func recallRanksByAppAndWordsAndHandlesNoRoutes() throws {
    let routes = store()
    #expect(routes.recall(goal: "make a new note", characters: 2_000) == .init())
    let notes = try #require(routes.save(goal: "make a new note about groceries", completion: try done(plan()), isSensitive: ordinary))
    routes.save(goal: "make a new calendar event for friday", completion: try done(plan(app: "Calendar")), isSensitive: ordinary)
    let found = routes.recall(goal: "make a new note about the trip", characters: 2_000)
    #expect(found.ids == [notes.id] && found.text.hasPrefix(LearnedRoutes.header) && found.text.contains("Step 0"))
    #expect(routes.recall(goal: "book a flight to Lisbon", front: "Notes", characters: 2_000).ids.isEmpty)
    #expect(routes.recall(goal: "make a new note about groceries", front: "Notes", characters: 40).text.count <= 40)
}

@Test func recallSearchesOnlyTheNamedAppsOfManyRoutes() throws {
    let routes = store()
    let completion = try done(plan(app: "Calendar"))
    for number in 0..<LearnedRoutes.maxRoutes { routes.save(goal: "make event\(number) planning\(number)", completion: completion, isSensitive: ordinary) }
    #expect(routes.recall(goal: "make event3 planning3 in Calendar", characters: 2_000).ids.count == 1)
    #expect(routes.recall(goal: "make event3 planning3 in Notes", characters: 2_000).ids.isEmpty)
}

@Test func aRouteIsDemotedAfterTwoMissesAndAVerifiedRunReplacesIt() throws {
    let routes = store()
    let completion = try done(plan())
    let route = try #require(routes.save(goal: "make a new note about groceries", completion: completion, isSensitive: ordinary))
    routes.finished([route.id], verified: false)
    #expect(routes.recall(goal: "make a new note about groceries", characters: 2_000).ids == [route.id])
    routes.finished([route.id], verified: false)
    #expect(routes.all().first?.demoted == true && routes.recall(goal: "make a new note about groceries", characters: 2_000).ids.isEmpty)
    let again = try #require(routes.save(goal: "make a new note about groceries", completion: completion, isSensitive: ordinary))
    #expect(again.id == route.id && !again.demoted && routes.all().count == 1)
    #expect(routes.recall(goal: "make a new note about groceries", characters: 2_000).ids == [route.id])
}

@Test func aTurnEndScoresOfferedRoutesOnlyWhenAPlanWasTried() throws {
    let routes = store()
    let route = try #require(routes.save(goal: "make a new note", completion: try done(plan()), isSensitive: ordinary))
    routes.ended(.complete, plan: PlanState(), offered: [route.id], goal: nil, isSensitive: ordinary)
    routes.ended(.stopped, plan: plan(proof: .unverified("x")), offered: [route.id], goal: nil, isSensitive: ordinary)
    #expect(routes.all().first?.failures == 0)
    routes.ended(.complete, plan: plan(proof: .unverified("x")), offered: [route.id], goal: "make a new note", isSensitive: ordinary)
    #expect(routes.all().first?.failures == 1)
    routes.ended(.complete, plan: plan(), offered: [route.id], goal: "make a new note", isSensitive: ordinary)
    #expect(routes.all().first?.failures == 0)
}

@Test func removingARouteReachesAnotherReaderOfTheFile() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-routes-\(UUID().uuidString)/routes.json")
    let (one, two) = (LearnedRoutes(file: file), LearnedRoutes(file: file))
    let route = try #require(one.save(goal: "make a new note", completion: try done(plan()), isSensitive: ordinary))
    #expect(two.all().count == 1 && two.remove(id: route.id) && one.all().isEmpty && !one.remove(id: "nope"))
}

@Test func stepTextIsKeptWhenLongAndIdentifiersAndQuotedSpansAreTaken() throws {
    let routes = store()
    let state = PlanState()
    let text = #"In Mail reply to alex@example.com about "Q3 budget" and attach ~/Downloads/plan.pdf, then check https://x.test/a?id=7 and confirm the draft shows the attachment"#
    state.replace([.init(step: text, status: .completed, check: PlanCheck(kind: .element, app: "Mail", target: "Draft", expected: ""), proof: .checked("saw"), actions: [.init(tool: "computer", arguments: #"{"action":"click"}"#, app: "Mail")])])
    let saved = try #require(routes.save(goal: "reply to the last email", completion: try done(state), isSensitive: ordinary))
    let kept = try #require(saved.steps.first?.text)
    #expect(kept.hasPrefix("In Mail reply to ") && kept.hasSuffix("confirm the draft shows the attachment") && kept != LearnedRoutes.placeholder)
    #expect(!kept.contains("alex@") && !kept.contains("Q3 budget") && !kept.contains("Downloads") && !kept.contains("id=7"))
    #expect(LearnedRoutes.stepText("key sk-abcdefghijklmnopqrstuvwxyz123456") == LearnedRoutes.placeholder)
}

@Test func aMissIsNotCountedAgainstARouteWhoseAppsThePlanNeverUsed() throws {
    let routes = store()
    let route = try #require(routes.save(goal: "make a new note", completion: try done(plan()), isSensitive: ordinary))
    let calendar = plan(app: "Calendar")
    routes.ended(.complete, plan: calendar, offered: [route.id], goal: nil, isSensitive: ordinary)
    #expect(routes.all().first?.failures == 0 && routes.all().first?.uses == 0)
    let notes = plan(proof: .unverified("x"))
    routes.ended(.complete, plan: notes, offered: [route.id], goal: nil, isSensitive: ordinary)
    #expect(routes.all().first?.failures == 1 && routes.all().first?.uses == 1)
}

private func fileStore() -> (LearnedRoutes, URL) {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rick-routes-\(UUID().uuidString)/routes.json")
    return (LearnedRoutes(file: file), file)
}

@Test func aFileWrittenBeforeFailuresExistedStillLoads() throws {
    let (routes, file) = fileStore()
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = #"[{"id":"a","goal":"g","apps":[],"steps":[],"saved":0}]"#
    try Data(old.utf8).write(to: file)
    #expect(routes.all().map(\.id) == ["a"] && routes.all().first?.failures == 0 && routes.all().first?.uses == 0)
}

@Test func anUndecodableFileIsKeptAsBadBeforeAnyWrite() throws {
    let (routes, file) = fileStore()
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: file)
    #expect(routes.all().isEmpty)
    routes.remove(id: "x")
    #expect(try String(contentsOf: file.appendingPathExtension("bad"), encoding: .utf8) == "not json")
}

@Test func aRemovalFromAnotherInstanceIsNotResurrected() throws {
    let (first, file) = fileStore()
    let saved = try #require(first.save(goal: "make a new note", completion: try done(plan()), isSensitive: ordinary))
    let other = LearnedRoutes(file: file)
    #expect(other.remove(id: saved.id))
    #expect(first.remove(id: "unrelated") == false)
    #expect(first.all().isEmpty && other.all().isEmpty)
}
