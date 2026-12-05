import Foundation
import GRDB
import RChat
import RCore
import RHome
import RStore
import RSync
import RTestSupport
import RToolsCore
import Testing
@testable import RPhone

private struct DenyingPresenter: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .deny }
}

private let stamp = Date(timeIntervalSince1970: 1_800_000_000)

private func insertTask(_ id: String, state: String = "requested", claimedBy: String? = nil, goal: String = "Export the October invoices", at: Date = stamp, in database: RickDatabase) async throws {
    try await database.writer.write { db in
        try db.execute(sql: "INSERT INTO mac_task (id, origin, conversation, goal, title, state, claimed_by, created_at, updated_at) VALUES (?, 'phone', 'chat', ?, 'Invoices', ?, ?, ?, ?)",
                       arguments: [id, goal, state, claimedBy, at, at])
    }
}

private func insertMac(in database: RickDatabase) async throws {
    try await database.writer.write { db in
        try db.execute(sql: "INSERT INTO presence (device, name, platform, state, heartbeat_at, app_version) VALUES ('mac-1', 'Studio', 'mac', 'sleeping', ?, '1.0')", arguments: [stamp])
    }
}

struct MacTaskTakeBackTests {
    @Test func aRequestNoMacClaimedComesBackWithItsBriefOnce() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let client = MacWorkClient(sync: sync, database: database, deviceID: "phone")
        try await insertTask("t1", in: database)

        #expect(try await client.cancelAndReturn("t1") == "Export the October invoices")
        #expect(try await database.reader.read { try Bool.fetchOne($0, sql: "SELECT cancel_requested FROM mac_task WHERE id = 't1'") } == true)
        #expect(sync.enqueuedKeys == [SyncKey(.macTask, SyncName.task("t1"))])
        await #expect(throws: MacWorkError.alreadyTaken) { try await client.cancelAndReturn("t1") }
    }

    @Test func aRequestAMacHoldsStaysOnTheMac() async throws {
        let database = try RickDatabase.inMemory(), sync = FakeSync()
        let client = MacWorkClient(sync: sync, database: database, deviceID: "phone")
        try await insertTask("claimed", state: "requested", claimedBy: "mac-1", in: database)
        try await insertTask("running", state: "running", claimedBy: "mac-1", in: database)

        await #expect(throws: MacWorkError.alreadyTaken) { try await client.cancelAndReturn("claimed") }
        await #expect(throws: MacWorkError.alreadyTaken) { try await client.cancelAndReturn("running") }
        await #expect(throws: MacWorkError.alreadyTaken) { try await client.cancelAndReturn("missing") }
        #expect(sync.enqueuedKeys.isEmpty)
    }

    @Test func aWaitingRequestStaysInTheSnapshotPastTheNewestSixty() async throws {
        let database = try RickDatabase.inMemory()
        let client = MacWorkClient(sync: FakeSync(), database: database, deviceID: "phone")
        try await insertTask("old-request", at: stamp, in: database)
        for n in 1...60 { try await insertTask("done-\(n)", state: "done", claimedBy: "mac-1", at: stamp.addingTimeInterval(Double(n)), in: database) }

        var shown: [TaskID] = []
        for await snapshot in client.snapshots() { shown = snapshot.tasks.map(\.id); break }
        #expect(shown.count == 61 && shown.last == "old-request")
    }
}

@MainActor struct PhoneHandOffToolTests {
    private func kit(_ database: RickDatabase) throws -> (PhoneTurnKit, PhoneTools.Services, Approver) {
        let home = RickHome(root: TestScratch.url("standalone-\(UUID().uuidString)"))
        try home.prepare()
        let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        let sessions = SessionManager(database: database)
        let services = PhoneTools.Services(
            memory: MemoryStore(directory: home.memory, embedder: nil), chats: sessions, scheduler: PhoneScheduler(agenda: AgendaStore(writer: database.writer)),
            events: EventKitStore.shared, fetcher: PhoneFetcher(), search: WebSearch(online: { false }), searchPath: { .unavailable(reason: "test") },
            undo: UndoJournal(directory: home.undo), work: MacWorkClient(sync: FakeSync(), database: database, deviceID: "phone"))
        let approver = Approver(settings: settings, presenter: DenyingPresenter(), sessionPass: .declined)
        return (PhoneTurnKit(database: database, home: home, settings: settings, tasks: TaskStore(database: database), approver: approver, services: services, usage: TokenLedger(url: nil), spend: SpendLedger(url: nil)), services, approver)
    }

    @Test func aSmallModelGetsOnlyTheMacTool() throws {
        let (_, services, approver) = try kit(try RickDatabase.inMemory())
        let tools = PhoneTools.make(services, approver: approver, trace: ToolTrace(), results: ResultBudget(contextTokens: 4_096), userWords: "close Xcode", taskID: nil, conversation: "chat",
                                    question: QuestionBox(), plan: PlanState(), macOnly: true)
        #expect(tools.map(\.name) == ["mac"])
    }

    @Test func aMacIsKnownOnlyOnceOneShowedPresence() async throws {
        let database = try RickDatabase.inMemory()
        let (kit, _, _) = try kit(database)
        #expect(await kit.hasMac() == false)
        try await insertMac(in: database)
        #expect(await kit.hasMac())
    }
}
