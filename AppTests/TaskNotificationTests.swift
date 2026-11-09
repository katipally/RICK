@testable import Rick
import Foundation
import RChat
import RCore
import XCTest

final class TaskNotificationTests: XCTestCase {
    private func ended(_ status: TaskStatus, outcome: TaskOutcome? = nil, summary: String = "Sent to alex.") -> TaskEvent {
        .ended(taskID: "t1", title: "Weekly report", status: status, outcome: outcome, summary: summary)
    }

    private func approval(_ risk: Risk, askEveryTime: Bool = false, summary: String = "Create notes.txt") -> TaskEvent {
        .approval(id: "a_1", request: ApprovalRequest(tool: "files", action: "write", summary: summary, risk: risk, askEveryTime: askEveryTime, taskID: "t1"), taskID: "t1", title: "Weekly report")
    }

    private func decide(_ event: TaskEvent, enabled: Bool = true, notchOpen: Bool = false) -> TaskNotification? {
        TaskNotificationPolicy.decide(event, enabled: enabled, notchOpen: notchOpen)
    }

    func testEndingsGetTheirOwnKindAndNameTheTask() {
        XCTAssertEqual(decide(ended(.completed))?.kind, .finished)
        XCTAssertEqual(decide(ended(.failed, outcome: .failed))?.kind, .failed)
        XCTAssertEqual(decide(ended(.failed, outcome: .limitReached))?.kind, .limitReached)
        XCTAssertEqual(decide(ended(.needsInput, outcome: .needsReview))?.kind, .question)
        XCTAssertEqual(decide(ended(.completed))?.title, "Weekly report")
        XCTAssertTrue(decide(ended(.completed))?.body.contains("Sent to alex.") == true)
    }

    func testARoutineThatWasRefusedAnApprovalNotifiesAsNotFinishedAndNamesTheAction() {
        let blocked = BlockedRun.note(["Send mail to Bob"]) ?? ""
        let note = decide(ended(.completed, outcome: .completed, summary: blocked))
        XCTAssertEqual(note?.kind, .failed)
        XCTAssertTrue(note?.body.hasPrefix("Blocked, needs approval: Send mail to Bob") == true && note?.body.contains("Routines cannot approve on their own") == true)
        XCTAssertEqual(decide(ended(.completed, summary: "Done. Blocked, needs approval is not at the start."))?.kind, .finished)
    }

    func testAStopTheUserMadeAndWorkInProgressNeverNotify() {
        for status in [TaskStatus.cancelled, .running, .queued, .waiting, .paused] { XCTAssertNil(decide(ended(status)), "\(status)") }
    }

    func testAQuestionNotifiesWithoutActions() {
        let note = decide(.question(taskID: "t1", title: "Backup", text: "Which folder?\nSecond line"))
        XCTAssertEqual(note?.kind, .question)
        XCTAssertEqual(note?.body, "Asks: Which folder?")
        XCTAssertFalse(note?.canDecide ?? true)
    }

    func testAQuestionTravelsAsADigestThatNeverCarriesItsText() {
        let digest = BackgroundTasks.digest("Which folder?")
        XCTAssertEqual(BackgroundTasks.digest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(digest, BackgroundTasks.digest("Which folder?"))
        XCTAssertNotEqual(digest, BackgroundTasks.digest("Which year?"))
        XCTAssertEqual(digest.count, 64)
        XCTAssertFalse(digest.contains("folder"))
    }

    func testOnlyAQuestionCanBeRepliedToFromTheBanner() {
        XCTAssertEqual(decide(.question(taskID: "t1", title: "Backup", text: "Which folder?"))?.canReply, true)
        XCTAssertEqual(decide(ended(.needsInput, outcome: .needsReview))?.canReply, true)
        XCTAssertEqual(decide(ended(.completed))?.canReply, false)
        XCTAssertEqual(decide(ended(.failed))?.canReply, false)
        for risk in [Risk.read, .reversibleWrite, .externalEffect, .destructive, .system] {
            XCTAssertEqual(decide(approval(risk))?.canReply, false, "\(risk)")
        }
    }

    func testOffAndAnOpenNotchSuppressEverything() {
        let events = [ended(.completed), ended(.failed), .question(taskID: "t1", title: "x", text: "?"), approval(.read)]
        for event in events {
            XCTAssertNil(decide(event, enabled: false))
            XCTAssertNil(decide(event, notchOpen: true))
        }
    }

    func testOnlyALowRiskApprovalThatMayBeRememberedGetsApproveAndDeny() {
        for risk in [Risk.read, .reversibleWrite] {
            let note = decide(approval(risk))
            XCTAssertEqual(note?.kind, .approval)
            XCTAssertEqual(note?.approvalID, "a_1")
            XCTAssertTrue(note?.canDecide == true, "\(risk)")
        }
        for risk in [Risk.externalEffect, .destructive, .system] {
            XCTAssertFalse(decide(approval(risk))?.canDecide ?? true, "\(risk)")
            XCTAssertEqual(decide(approval(risk))?.kind, .approval)
        }
        XCTAssertFalse(decide(approval(.read, askEveryTime: true))?.canDecide ?? true)
        XCTAssertFalse(decide(approval(.reversibleWrite, askEveryTime: true))?.canDecide ?? true)
    }

    func testOnlyAnApprovalIsUrgent() {
        XCTAssertEqual(decide(approval(.system))?.isUrgent, true)
        XCTAssertEqual(decide(ended(.completed))?.isUrgent, false)
        XCTAssertEqual(decide(ended(.failed))?.isUrgent, false)
    }

    func testBodiesAreOneClippedLineWithSecretsRedacted() {
        let long = String(repeating: "word ", count: 100)
        XCTAssertLessThanOrEqual(decide(ended(.completed, summary: long))?.body.count ?? .max, 230)
        let secret = decide(approval(.read, summary: "export API_KEY=sk-abcdefghijklmnopqrstuvwxyz0123456789"))
        XCTAssertFalse(secret?.body.contains("sk-abcdefghijklmnop") ?? true)
    }

    func testAnEmptyTitleFallsBackToRick() {
        XCTAssertEqual(decide(.ended(taskID: "t1", title: "", status: .completed, outcome: nil, summary: ""))?.title, "Rick")
    }
}
