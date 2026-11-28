import CloudKit
import Foundation
import RHome
import RStore
import RTestSupport
import Testing
@testable import RSync

private final class FakeAccount: SyncAccountProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    let user: String?

    init(user: String?) { self.user = user }

    var statusReads: Int { lock.withLock { reads } }

    func status() async -> SyncUnavailable? {
        lock.withLock { reads += 1 }
        return .noAccount
    }

    func userRecordName() async throws -> String {
        guard let user else { throw CKError(.notAuthenticated) }
        return user
    }

    var changes: AsyncStream<Void> { AsyncStream { _ in } }
}

@Suite struct AccountChangeTests {
    private func started(_ account: FakeAccount) async throws -> SyncCoordinator {
        let database = try RickDatabase.inMemory()
        let coordinator = SyncCoordinator(database: database, home: RickHome(root: TestScratch.url("device-\(UUID().uuidString)")), codecs: [], account: account)
        await coordinator.start()
        #expect(await settles { account.statusReads == 1 })
        return coordinator
    }

    @Test func theSignInOfTheEngineJustMadeKeepsThatEngine() async throws {
        let account = FakeAccount(user: "me")
        let coordinator = try await started(account)
        await coordinator.setEngineAccount(SyncAccountID.hash("me"))
        await coordinator.accountChanged(.signIn(currentUser: CKRecord.ID(recordName: "me")))
        #expect(account.statusReads == 1)
        #expect(await coordinator.engineAccount == SyncAccountID.hash("me"))
    }

    @Test func aDifferentAccountDropsTheEngineAndReevaluates() async throws {
        let account = FakeAccount(user: "me")
        let coordinator = try await started(account)
        await coordinator.setEngineAccount(SyncAccountID.hash("someone else"))
        await coordinator.accountChanged(.switchAccounts(previousUser: CKRecord.ID(recordName: "someone else"), currentUser: CKRecord.ID(recordName: "me")))
        #expect(account.statusReads == 2)
        #expect(await coordinator.engineAccount == nil)
    }

    @Test func anUnreadableAccountReevaluatesOnce() async throws {
        let account = FakeAccount(user: nil)
        let coordinator = try await started(account)
        await coordinator.setEngineAccount(SyncAccountID.hash("me"))
        await coordinator.accountChanged(.signIn(currentUser: CKRecord.ID(recordName: "me")))
        #expect(account.statusReads == 2)
        #expect(await coordinator.engineAccount == nil)
    }
}

extension SyncCoordinator {
    fileprivate func setEngineAccount(_ hash: String?) { engineAccount = hash }
}
