@testable import Rick
import CoreSpotlight
import Foundation
import RApps
import RHome
import RStore
import XCTest

@MainActor
final class SpotlightIntentsTests: XCTestCase {
    private func sessions() throws -> SessionManager { SessionManager(database: try RickDatabase.inMemory()) }

    private func chat(_ sessions: SessionManager, saying text: String) async throws -> String {
        let id = try await sessions.startConversation(source: "notch")
        try await sessions.append(role: .user, content: [.text(text)], status: .complete, to: id)
        return id
    }

    private func summary(_ sessions: SessionManager, _ id: String) async throws -> SessionManager.SegmentSummary {
        let found = await sessions.segment(id)
        return try XCTUnwrap(found)
    }

    private func memory() -> MemoryStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rick-spotlight-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return MemoryStore(directory: directory, embedder: nil)
    }

    func testAChatIsIndexedUnderItsLinkWithItsFirstMessageForATitle() async throws {
        let sessions = try sessions()
        let id = try await chat(sessions, saying: "Plan the Lisbon trip")
        let chatSummary = try await summary(sessions, id)
        let item = try XCTUnwrap(SpotlightItem.chat(chatSummary))
        XCTAssertEqual(item.title, "Plan the Lisbon trip")
        XCTAssertEqual(item.link, DeepLink.chat(id).url)
        XCTAssertEqual(item.domain, SpotlightItem.chatDomain)
        XCTAssertEqual(item.searchable.uniqueIdentifier, "rick://chat/\(id)")
    }

    func testAChatWithNothingInItOrThatLooksLikeASecretStaysOutOfTheIndex() async throws {
        let sessions = try sessions()
        let empty = try await sessions.startConversation(source: "notch")
        let emptySummary = try await summary(sessions, empty)
        XCTAssertNil(SpotlightItem.chat(emptySummary))
        let secret = try await chat(sessions, saying: "my password is hunter2hunter2")
        let secretSummary = try await summary(sessions, secret)
        XCTAssertNil(SpotlightItem.chat(secretSummary))
        let archived = try await sessions.createSideChat(title: "Old side topic")
        try await sessions.setArchived(true, for: archived)
        let archivedSummary = try await summary(sessions, archived)
        XCTAssertNil(SpotlightItem.chat(archivedSummary))
    }

    func testALongTitleIsCutAndAMemoryOpensTheMemoryList() async throws {
        let store = memory()
        let long = try await store.remember(String(repeating: "word ", count: 50), source: "I said so")
        let item = SpotlightItem.memory(long)
        XCTAssertEqual(item?.title.count, SpotlightItem.titleLimit)
        XCTAssertEqual(item?.link, DeepLink.memory(fact: long.id).url)
    }

    func testTheChatQueryFindsByMessageAndByNameWithoutRepeats() async throws {
        let sessions = try sessions()
        let lisbon = try await chat(sessions, saying: "Plan the Lisbon trip")
        _ = try await chat(sessions, saying: "Fix the printer")
        try await sessions.rename(segmentID: lisbon, title: "Lisbon plans")
        let byName = try await ChatEntityQuery.find("lisbon", in: sessions)
        XCTAssertEqual(byName.map(\.id), [lisbon])
        XCTAssertEqual(byName.first?.title, "Lisbon plans")
        let none = try await ChatEntityQuery.find("zebra", in: sessions)
        XCTAssertTrue(none.isEmpty)
        let blank = try await ChatEntityQuery.find("  ", in: sessions)
        XCTAssertEqual(blank.count, 2, "a blank search suggests the newest chats")
    }

    func testTheSuggestedChatsAreCappedForAHugeHistory() async throws {
        let sessions = try sessions()
        for number in 0..<(ChatEntityQuery.listed + 5) { _ = try await chat(sessions, saying: "Chat \(number)") }
        let recent = try await ChatEntityQuery.recent(in: sessions)
        XCTAssertEqual(recent.count, ChatEntityQuery.listed)
    }

    func testTheMemoryQueryFindsByWordsAndIsEmptyWithNoStore() async throws {
        let none = await MemoryEntityQuery.find("cat", in: nil)
        XCTAssertTrue(none.isEmpty)
        let store = memory()
        let saved = try await store.remember("The user's cat is called Pixel.", source: "my cat is called Pixel")
        let found = await MemoryEntityQuery.find("pixel", in: store)
        XCTAssertEqual(found.map(\.id), [saved.id])
        XCTAssertEqual(found.first?.text, saved.text)
    }

    func testALinkContinuesFromSystemSearchAndFromTheOpenChatActivity() throws {
        let picked = NSUserActivity(activityType: CSSearchableItemActionType)
        picked.userInfo = [CSSearchableItemActivityIdentifier: "rick://chat/abc"]
        XCTAssertEqual(DeepLink(activity: picked), .chat("abc"))
        let open = NSUserActivity(activityType: ChatHandoff.activityType)
        open.userInfo = [ChatHandoff.idKey: "xyz"]
        XCTAssertEqual(DeepLink(activity: open), .chat("xyz"))
        XCTAssertNil(DeepLink(activity: NSUserActivity(activityType: "other")))
        XCTAssertEqual(DeepLink(url: DeepLink.routines.url), .routines)
    }

    func testEachEnabledAppCommandIsIndexedUnderItsLink() {
        let url = AppBackend.urlScheme(template: "keynote:///new")
        let map = AppMap(bundleID: "com.apple.iWork.Keynote", appName: "Keynote", summary: "Slides.", useWhen: ["present"], groups: [
            CommandGroup(name: "decks", commands: [AppCommand(name: "new-presentation", summary: "Makes a deck.", risk: .write, backend: url), AppCommand(name: "hidden", summary: "x", risk: .read, backend: url, enabled: false)])])
        let items = SpotlightItem.commands(of: map)
        XCTAssertEqual(items.count, 1)
        let item = items[0]
        XCTAssertEqual(item.title, "Keynote: new presentation")
        XCTAssertEqual(item.detail, "Makes a deck.")
        XCTAssertEqual(item.domain, SpotlightItem.appDomain)
        XCTAssertEqual(item.link.absoluteString, "rick://app/com.apple.iWork.Keynote/new-presentation")
        XCTAssertEqual(Set(item.keywords), ["Keynote", "decks", "new", "presentation", "present"])
    }

    func testARoutinePromptThatLooksLikeASecretIsNotIndexed() async throws {
        let store = RoutineStore(database: try .inMemory())
        let plain = try await store.add(RoutineDraft(name: "Brief", prompt: "Summarize my calendar", schedule: .every(seconds: 3600)))
        let secret = try await store.add(RoutineDraft(name: "Deploy", prompt: "my password is hunter2hunter2", schedule: .every(seconds: 3600)))
        XCTAssertEqual(SpotlightItem.routine(plain).detail, "Summarize my calendar")
        XCTAssertNil(SpotlightItem.routine(secret).detail)
        XCTAssertEqual(RoutineEntity(secret).prompt, "")
    }

    func testALinkOpensWhateverTheCaseOfItsSchemeAndHost() {
        for text in ["rick://open", "RICK://OPEN", "rick://open/", "rick://open?from=shortcut"] {
            XCTAssertEqual(DeepLink(url: URL(string: text)!), .open, text)
        }
        XCTAssertEqual(DeepLink(url: URL(string: "Rick://Chat/AbC")!), .chat("AbC"), "the id keeps its case")
        XCTAssertNil(DeepLink(url: URL(string: "rick:open")!))
        XCTAssertNil(DeepLink(url: URL(string: "https://open")!))
    }

    func testAnAppCommandLinkRoundTrips() {
        let link = DeepLink.app(bundleID: "com.example.app", command: "do-it")
        XCTAssertEqual(link.url.absoluteString, "rick://app/com.example.app/do-it")
        XCTAssertEqual(DeepLink(url: link.url), link)
        XCTAssertNil(DeepLink(url: URL(string: "rick://app/com.example.app")!))
        XCTAssertNil(DeepLink(url: URL(string: "rick://app/a/b/c")!))
    }

    func testTheOpenChatActivityStaysOnThisMac() async throws {
        let sessions = try sessions()
        let id = try await chat(sessions, saying: "Hello")
        let opened = try await summary(sessions, id)
        let activity = ChatHandoff.activity(for: opened)
        XCTAssertFalse(activity.isEligibleForHandoff)
        XCTAssertFalse(activity.isEligibleForSearch)
        XCTAssertEqual(activity.appEntityIdentifier?.identifier, id)
    }

    func testTheVersionMarkNeverBatchesTheDefaultIndex() async throws {
        let suite = "rick-spotlight-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = SpotlightIndex(suiteName: suite)
        let (v3, v4) = (Data("3".utf8), Data("4".utf8))
        let fresh = await index.needsRebuild(version: v3)
        XCTAssertTrue(fresh)
        await index.markBuilt(version: v3)
        let same = await index.needsRebuild(version: v3), newer = await index.needsRebuild(version: v4)
        XCTAssertFalse(same)
        XCTAssertTrue(newer)
    }
}
