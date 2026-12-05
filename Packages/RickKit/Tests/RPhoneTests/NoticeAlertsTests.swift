import CloudKit
import Foundation
import GRDB
import RStore
import RSync
import Testing
@testable import RPhone

struct NoticeAlertsTests {
    private func subscription(_ kind: WorkNotice.Kind) throws -> CKQuerySubscription {
        try #require(NoticeAlerts.subscriptions().first { $0.subscriptionID == NoticeAlerts.subscriptionID(kind) })
    }

    @Test func oneCreationSubscriptionPerKindInTheWorkZone() throws {
        let all = NoticeAlerts.subscriptions()
        #expect(Set(all.map(\.subscriptionID)).count == WorkNotice.Kind.allCases.count)
        for kind in WorkNotice.Kind.allCases {
            let sub = try subscription(kind)
            #expect(sub.recordType == "Notice")
            #expect(sub.zoneID == SyncZone.work.id)
            #expect(sub.querySubscriptionOptions == [.firesOnRecordCreation])
            #expect(sub.predicate.predicateFormat == "kind == \"\(kind.rawValue)\"")
        }
    }

    @Test func alertTextComesFromTheRecordTitleThroughTheCatalog() throws {
        for kind in WorkNotice.Kind.allCases {
            let info = try #require(try subscription(kind).notificationInfo)
            #expect(info.titleLocalizationKey == "notice.\(kind.rawValue).title")
            #expect(info.alertLocalizationKey == "notice.body")
            #expect(info.alertLocalizationArgs == ["title"])
            #expect(info.alertBody == nil)
            #expect(info.desiredKeys == ["kind", "taskId", "approvalId", "title", "replies"])
            #expect(info.shouldSendContentAvailable)
            #expect(!info.shouldBadge)
        }
    }

    @Test func approvalsOfferTheButtonsTheirRiskAllows() throws {
        #expect(try subscription(.needsYou).notificationInfo?.category == NoticeAlerts.reviewCategory)
        #expect(try subscription(.needsYouQuick).notificationInfo?.category == NoticeAlerts.quickCategory)
        #expect(try subscription(.needsYouSecure).notificationInfo?.category == NoticeAlerts.secureCategory)
    }

    @Test func aMacTasksEndOrQuestionOffersAReplyField() throws {
        for kind in [WorkNotice.Kind.question, .finished, .failed, .reply] { #expect(try subscription(kind).notificationInfo?.category == NoticeAlerts.replyCategory) }
        #expect(try subscription(.nudge).notificationInfo?.category == NoticeAlerts.plainCategory)
    }

    private func payload(subscription: String, fields: [String: String]) -> [AnyHashable: Any] {
        ["ck": ["ce": 2, "cid": SyncZone.containerID, "nid": "n-1",
                "qry": ["dbs": 1, "fo": 1, "rid": "notice-1", "sid": subscription, "zid": "rick-work", "zoid": "_owner", "af": fields]] as [String: Any],
         "aps": ["alert": ["title-loc-key": "notice.needsYou.title"], "content-available": 1] as [String: Any]]
    }

    @Test func anApprovalAlertRoutesToTheRequestItNames() {
        let info = payload(subscription: NoticeAlerts.subscriptionID(.needsYou), fields: ["kind": "needsYou", "taskId": "t-9", "approvalId": "a-2"])
        #expect(NoticeTarget(userInfo: info) == .approval("a-2"))
    }

    @Test func anApprovalAlertWithoutARequestFallsBackToTheTaskThenTheNewest() {
        let info = payload(subscription: NoticeAlerts.subscriptionID(.needsYou), fields: ["kind": "needsYou", "taskId": "t-9"])
        #expect(NoticeTarget(userInfo: info) == .newestApproval(task: "t-9"))
        #expect(NoticeTarget(userInfo: payload(subscription: NoticeAlerts.subscriptionID(.needsYou), fields: ["kind": "needsYou"])) == .newestApproval(task: nil))
    }

    @Test func finishedFailedAndQuestionAlertsRouteToTheTask() {
        for kind in [WorkNotice.Kind.finished, .failed, .question] {
            #expect(NoticeTarget(userInfo: payload(subscription: NoticeAlerts.subscriptionID(kind), fields: ["kind": kind.rawValue, "taskId": "t-3"])) == .task("t-3"))
        }
        #expect(NoticeTarget(userInfo: payload(subscription: NoticeAlerts.subscriptionID(.question), fields: ["kind": "question"])) == nil)
    }

    @Test func aReplyAlertRoutesToItsConversation() {
        let info = payload(subscription: NoticeAlerts.subscriptionID(.reply), fields: ["kind": "reply", "taskId": "seg-1"])
        #expect(NoticeTarget(userInfo: info) == .thread("seg-1"))
        #expect(NoticeTarget(userInfo: payload(subscription: NoticeAlerts.subscriptionID(.reply), fields: ["kind": "reply"])) == nil)
    }

    @Test func aReplyNoticeStagedTwiceUnderOneMessageIsOneRecord() async throws {
        let database = try RickDatabase.inMemory()
        let notice = WorkNotice(kind: .reply, title: "Done", taskID: "seg-1")
        let first = try await database.writer.write { try notice.stage(in: $0, id: "m-1") }
        let second = try await database.writer.write { try notice.stage(in: $0, id: "m-1") }
        #expect(first == second && first.name == SyncName.notice("m-1"))
        let drafts = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM sync_state WHERE key LIKE 'notice.%'") }
        #expect(drafts == 1)
    }

    @Test func aNoticeDraftSendsItsRequestAndTaskAndReadsBackWithoutOne() async throws {
        let database = try RickDatabase.inMemory()
        let key = try await database.writer.write { try WorkNotice(kind: .needsYou, title: "Tidy downloads", taskID: "t-1", approvalID: "a-1").stage(in: $0) }
        let record = CKRecord(recordType: SyncType.notice.rawValue, recordID: CKRecord.ID(recordName: key.name, zoneID: SyncZone.work.id))
        let outcome = try await database.writer.write { try NoticeCodec().encode(key, into: record, in: $0) }
        #expect(outcome == .send)
        #expect(record["kind"] as? String == "needsYou" && record["title"] as? String == "Tidy downloads")
        #expect(record["taskId"] as? String == "t-1" && record["approvalId"] as? String == "a-1")
        let older = try JSONDecoder().decode(WorkNotice.self, from: Data(#"{"kind":"needsYou","title":"x","createdAt":0}"#.utf8))
        #expect(older.approvalID == nil)
    }

    @Test func aReminderNudgeNamesItsAgendaItemAndStillRoutesNowhere() {
        let info = payload(subscription: NoticeAlerts.subscriptionID(.nudge), fields: ["kind": "nudge", "taskId": "agenda-1"])
        #expect(NoticeTarget.reminder(userInfo: info) == "agenda-1")
        #expect(NoticeTarget(userInfo: info) == nil)
        #expect(NoticeTarget.reminder(userInfo: payload(subscription: NoticeAlerts.subscriptionID(.question), fields: ["kind": "question", "taskId": "t-3"])) == nil)
    }

    @Test func otherPayloadsRouteNowhere() {
        #expect(NoticeTarget(userInfo: payload(subscription: NoticeAlerts.subscriptionID(.nudge), fields: ["kind": "nudge"])) == nil)
        #expect(NoticeTarget(userInfo: payload(subscription: "com.apple.coredata.cloudkit.zone", fields: ["kind": "needsYou", "taskId": "t"])) == nil)
        #expect(NoticeTarget(userInfo: ["aps": ["alert": "hi"]]) == nil)
    }

    @Test func aReplyPreviewLosesItsMarkupAndEndsAtAWord() {
        #expect(NoticePreview.line("## Plan\n\n- **Call** Sam\n- Read `notes.md` and [this](https://example.com)", limit: 200) == "Plan Call Sam Read notes.md and this")
        #expect(NoticePreview.line("one two three four", limit: 10) == "one two\u{2026}")
        #expect(NoticePreview.line("one two three four", limit: 8) == "one two\u{2026}")
        #expect(NoticePreview.line("abcdefghij", limit: 5) == "abcd\u{2026}")
    }
}
