import Foundation
import RChat
import RCore
import RHome
import RStore
import RSync
import RTestSupport
import RToolsCore
import RTurn
import Testing
@testable import RPhone

private struct SilentPresenter: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .deny }
}

private struct FreeLeases: ThreadLeasing {
    func acquire(segment: String) async throws -> ThreadLease { ThreadLease(segment: segment, token: "t", expiresAt: .distantFuture) }
    func renew(_ lease: ThreadLease) async throws -> ThreadLease { lease }
    func release(_ lease: ThreadLease) async {}
}

private struct ScriptedModel: ChatModel {
    let script: @Sendable (AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) async throws -> Void
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do { try await script(continuation); continuation.finish() } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

/// A phone whose model says `reply` to whatever it is asked, with the prompts it was asked kept.
@MainActor private struct Phone {
    let service: PhoneTurnService
    let sessions: SessionManager
    let prompts = PromptLog()

    final class PromptLog: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var all: [String] { lock.withLock { seen } }
        func add(_ prompt: String) { lock.withLock { seen.append(prompt) } }
    }

    init(script: @escaping @Sendable (AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) async throws -> Void) throws {
        let database = try RickDatabase.inMemory()
        let home = RickHome(root: TestScratch.url("phone-\(UUID().uuidString)"))
        try home.prepare()
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let tasks = TaskStore(database: database)
        sessions = SessionManager(database: database)
        let tools = PhoneTools.Services(
            memory: MemoryStore(directory: home.memory, embedder: nil), chats: sessions, scheduler: PhoneScheduler(agenda: AgendaStore(writer: database.writer)),
            events: EventKitStore.shared, fetcher: PhoneFetcher(), search: WebSearch(online: { false }), searchPath: { .unavailable(reason: "test") },
            undo: UndoJournal(directory: home.undo), work: MacWorkClient(sync: FakeSync(), database: database, deviceID: "phone"))
        let kit = PhoneTurnKit(database: database, home: home, settings: settings, tasks: tasks, approver: Approver(settings: settings, presenter: SilentPresenter(), sessionPass: .declined),
                               services: tools, usage: TokenLedger(url: nil), spend: SpendLedger(url: nil))
        let log = prompts
        let runner = TurnRunner(store: tasks, waits: nil, sessions: sessions) { job in
            log.add(job.prompt)
            return PreparedTurn(model: ScriptedModel(script: script), request: ModelRequest(messages: job.history + [.user(job.prompt)]))
        }
        service = PhoneTurnService(runner: runner, kit: kit, leases: FreeLeases(), sessions: sessions)
    }

    func finish() async {
        for await update in service.updates { if case .finished = update { break } }
        while service.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// A conversation whose last reply stopped at its limit.
    func limitedConversation() async throws -> String {
        let segment = try await sessions.startConversation(source: "phone")
        _ = try await sessions.append(role: .user, content: [.text("research it")], status: .complete, to: segment)
        _ = try await sessions.append(role: .assistant, content: [.text("Half done.")], status: .complete, to: segment)
        return segment
    }
}

@MainActor @Suite struct PhoneTurnServiceTests {
    @Test func continuingAfterALimitAnswersTheContinuePromptWithoutAddingAMessageFromThePerson() async throws {
        let phone = try Phone { c in c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn)) }
        let segment = try await phone.limitedConversation()

        try await phone.service.continueAfterLimit(in: segment)
        await phone.finish()

        let messages = await phone.sessions.messages(inSegment: segment)
        #expect(phone.prompts.all == [PhoneTurnService.continuePrompt])
        #expect(messages.filter { $0.role == .user }.count == 1)
        #expect(messages.filter { $0.role == .assistant }.count == 2)
        #expect(!phone.service.isRunning)
    }

    @Test func continuingWhileAReplyIsRunningIsRefusedAndTheRunningTurnIsKept() async throws {
        let phone = try Phone { _ in try await Task.sleep(for: .seconds(60)) }
        let segment = try await phone.limitedConversation()
        try await phone.service.continueAfterLimit(in: segment)

        await #expect(throws: PhoneTurnError.busy) { try await phone.service.continueAfterLimit(in: segment) }
        #expect(phone.service.isRunning)
        await phone.service.stop()
    }

    @Test func continuingAConversationThatNoLongerExistsFailsAndLeavesThePhoneFree() async throws {
        let phone = try Phone { c in c.yield(.stop(.endTurn)) }
        await #expect(throws: (any Error).self) { try await phone.service.continueAfterLimit(in: "gone") }
        #expect(!phone.service.isRunning)
    }
}
