import Foundation
import RHome
import RStore

/// What the sidebar lists: the main chat, pinned and other side chats and archived ones, and the matches of a search.
@MainActor @Observable
final class ChatsModel {
    typealias Summary = SessionManager.SegmentSummary

    private(set) var main: Summary?
    /// Pinned side chats, which sit above the others.
    private(set) var pinned: [Summary] = []
    private(set) var sideChats: [Summary] = []
    private(set) var archived: [Summary] = []
    private(set) var results: [Summary] = []
    /// The list holds `sideChatLimit` chats, so older ones exist and only search finds them.
    private(set) var truncated = false

    @ObservationIgnored private var sessions: SessionManager?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var coalescing: Task<Void, Never>?
    @ObservationIgnored private var searchToken = 0

    static let sideChatLimit = 100
    private static let resultLimit = 40
    private static let coalesce = Duration.milliseconds(500)

    /// A wide layout shows the sidebar before the services exist, so a list asked for earlier is read now.
    func attach(_ sessions: SessionManager) {
        self.sessions = sessions
        if loaded { Task { await refresh() } }
    }

    /// Two indexed reads: `segment_day` for the main chat, `segment_side` for the side chats, at most 100.
    func refresh() async {
        loaded = true
        guard let sessions else { return }
        async let found = sessions.mainChat()
        let chats = (try? await sessions.sideChats(limit: Self.sideChatLimit)) ?? []
        let newest = await found
        if newest != main { main = newest }
        let (pinnedNow, sideNow, archivedNow) = (chats.filter { $0.pinned && !$0.archived }, chats.filter { !$0.pinned && !$0.archived }, chats.filter(\.archived))
        if pinnedNow != pinned { pinned = pinnedNow }
        if sideNow != sideChats { sideChats = sideNow }
        if archivedNow != archived { archived = archivedNow }
        let capped = chats.count >= Self.sideChatLimit
        if capped != truncated { truncated = capped }
    }

    /// A chat changed, on this phone or in iCloud. The list refreshes once for a burst, and only after the sidebar has been read once.
    func changed() {
        guard loaded else { return }
        coalescing?.cancel()
        coalescing = Task { [self] in
            guard (try? await Task.sleep(for: Self.coalesce)) != nil else { return }
            await refresh()
        }
    }

    /// FTS5 over messages, the newest chats first, at most 40. Only the newest search may set the results.
    func search(_ text: String) async {
        searchToken += 1
        let token = searchToken
        guard let sessions, !text.allSatisfy(\.isWhitespace) else { results = []; return }
        let found = try? await sessions.search(text, limit: Self.resultLimit).hits.map(\.summary)
        if token == searchToken, let found { results = found }
    }

    func newSideChat() async -> String? {
        guard let sessions else { return nil }
        do {
            let id = try await sessions.createSideChat(title: "", source: "phone")
            await refresh()
            return id
        } catch {
            RickLog.error("Could not start a side chat: \(error.localizedDescription)")
            return nil
        }
    }

    func setArchived(_ id: String, _ on: Bool) async {
        await change("archive") { try await $0.setArchived(on, for: id) }
    }

    func setPinned(_ id: String, _ on: Bool) async {
        await change("pin") { try await $0.setPinned(on, for: id) }
    }

    func rename(_ id: String, to title: String) async {
        await change("rename") { try await $0.rename(segmentID: id, title: title) }
    }

    private func change(_ what: String, _ work: (SessionManager) async throws -> Void) async {
        guard let sessions else { return }
        do { try await work(sessions) } catch { RickLog.error("Could not \(what) a chat: \(error.localizedDescription)") }
        await refresh()
    }
}
