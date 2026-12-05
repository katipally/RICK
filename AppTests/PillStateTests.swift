@testable import Rick
import AppKit
import RChat
import RCore
import RHome
import RStore
import SwiftUI
import XCTest

@MainActor
final class PillStateTests: XCTestCase {
    private func resolve(_ edit: (inout PillState.Inputs) -> Void = { _ in }) -> PillState {
        var input = PillState.Inputs()
        edit(&input)
        return PillState.resolve(input)
    }

    // MARK: - Which state wins

    func testAnIdleHomeIsTheComposer() {
        XCTAssertEqual(resolve(), .composer)
    }

    func testAClosedNotchSaysOfflineUntilTheNetworkReturnsAndWorkStillWins() {
        XCTAssertEqual(resolve { $0.offline = true }, .offline)
        XCTAssertEqual(resolve { $0.offline = false }, .composer, "the network came back")
        XCTAssertEqual(resolve { $0.offline = true; $0.responding = true; $0.status = .thinking }, .thinking, "a turn on the model on this Mac still shows its work")
        XCTAssertEqual(resolve { $0.offline = true; $0.approval = true }, .approval)
    }

    func testVoiceWinsOverEverythingElse() {
        let busy: (inout PillState.Inputs) -> Void = { $0.approval = true; $0.scrolledUp = true; $0.responding = true; $0.status = .replying; $0.failed = true }
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .preparing }, .preparing)
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .listening; $0.clickDictation = true }, .listening(stop: true))
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .listening }, .listening(stop: false))
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .finishing; $0.clickDictation = true }, .listening(stop: false), "nothing to stop once it is sending")
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .notice }, .notice)
    }

    func testAnApprovalWinsOverBrowsingAndTheRunningReply() {
        XCTAssertEqual(resolve { $0.approval = true; $0.scrolledUp = true; $0.responding = true; $0.status = .thinking }, .approval)
        XCTAssertEqual(resolve { $0.approval = true; $0.tab = .settings }, .approval)
    }

    func testAPausedRunWinsOverBrowsingAndTheRunningReplyButNotAnApprovalOrQuestion() {
        let running: (inout PillState.Inputs) -> Void = { $0.paused = true; $0.responding = true; $0.status = .tool("shell", argument: "run ls -la") }
        XCTAssertEqual(resolve(running), .paused)
        XCTAssertEqual(resolve { running(&$0); $0.scrolledUp = true }, .paused, "Resume must stay reachable while browsing up")
        XCTAssertEqual(resolve { running(&$0); $0.tab = .settings }, .paused, "Resume follows the run to every tab")
        XCTAssertEqual(resolve { running(&$0); $0.speaking = true; $0.failed = true }, .paused)
        XCTAssertEqual(resolve { running(&$0); $0.approval = true }, .approval)
        XCTAssertEqual(resolve { running(&$0); $0.question = true }, .question)
        XCTAssertEqual(resolve { running(&$0); $0.voice = .listening }, .listening(stop: false))
    }

    func testAnIPhoneHoldingControlHidesResumeButNotAnApproval() {
        let held: (inout PillState.Inputs) -> Void = { $0.remote = true; $0.paused = true; $0.responding = true; $0.status = .thinking }
        XCTAssertEqual(resolve(held), .remote, "Resume would run the agent beside the iPhone")
        XCTAssertEqual(resolve { held(&$0); $0.approval = true }, .approval)
        XCTAssertEqual(resolve { held(&$0); $0.remote = false }, .paused, "taken back: Resume returns")
    }

    func testAHoldLeftOverAfterTheRunEndedShowsNoPausedPill() {
        XCTAssertEqual(resolve { $0.paused = true }, .composer)
        XCTAssertEqual(resolve { $0.paused = true; $0.responding = true; $0.status = .thinking }, .paused)
        XCTAssertEqual(resolve { $0.responding = true; $0.status = .tool("shell", argument: "run ls -la") }, .working, "released: back to the tool")
    }

    func testAPausedPillFloatsOnAClosedNotchAndIsNotARunningReply() {
        XCTAssertTrue(PillState.paused.floatsWhenClosed)
        XCTAssertFalse(PillState.paused.isRunning, "a pause that ends with the run earns no Done")
        XCTAssertFalse(PillState.paused.isCard)
        XCTAssertFalse(PillState.paused.isVoice)
        XCTAssertEqual(PillState.paused.spoken(), "Paused, you took over")
    }

    func testAnApprovalOnAClosedNotchFloatsInThePillInsteadOfOpeningIt() {
        let state = resolve { $0.approval = true }
        XCTAssertEqual(state, .approval)
        XCTAssertTrue(state.floatsWhenClosed)
    }

    func testBrowsingUpOnHomeShowsLatestWithStopOnlyWhileTheReplyRuns() {
        XCTAssertEqual(resolve { $0.scrolledUp = true; $0.responding = true }, .latest(stop: true))
        XCTAssertEqual(resolve { $0.scrolledUp = true; $0.status = .replying }, .latest(stop: false), "a status held after the run ended offers no Stop")
        XCTAssertEqual(resolve { $0.scrolledUp = true }, .latest(stop: false))
        XCTAssertEqual(resolve { $0.scrolledUp = true; $0.tab = .activity }, .hidden, "only Chats browses")
    }

    func testTheRunningReplyShowsThinkingThenTheToolThenReplying() {
        XCTAssertEqual(resolve { $0.responding = true }, .thinking, "a run with no status yet is still thinking")
        XCTAssertEqual(resolve { $0.responding = true; $0.status = .thinking }, .thinking)
        XCTAssertEqual(resolve { $0.responding = true; $0.status = .tool("shell", argument: "run ls -la") }, .working)
        XCTAssertEqual(resolve { $0.responding = true; $0.status = .replying }, .replying)
        XCTAssertEqual(resolve { $0.status = .replying }, .replying, "the 0.5 second hold keeps it after the run ends")
        XCTAssertEqual(resolve { $0.responding = true; $0.tab = .settings }, .thinking, "Stop follows the run to every tab")
    }

    func testAFailedRunOffersRetryUntilTheComposerIsBack() {
        XCTAssertEqual(resolve { $0.failed = true }, .failure)
        XCTAssertEqual(resolve { $0.failed = true; $0.responding = true }, .thinking, "a retry in flight takes over")
        XCTAssertEqual(resolve { $0.failed = true; $0.tab = .activity }, .hidden)
    }

    func testOnlyTheChatsTabHasAComposer() {
        XCTAssertEqual(resolve { $0.tab = .chats }, .composer)
        for tab in [NotchViewModel.Tab.activity, .connections, .settings] { XCTAssertEqual(resolve { $0.tab = tab }, .hidden, "\(tab)") }
    }

    func testASpokenShortReplyTakesItsTextIntoThePillAndOtherSpeechKeepsTheMark() {
        XCTAssertEqual(resolve { $0.speaking = true; $0.glance = "Opened Safari." }, .reply("Opened Safari."))
        XCTAssertEqual(resolve { $0.speaking = true }, .speaking)
        XCTAssertEqual(resolve { $0.glance = "Opened Safari." }, .composer, "a reply that is not being said has no business in the open slot")
        XCTAssertEqual(resolve { $0.speaking = true; $0.glance = "Opened Safari."; $0.responding = true; $0.status = .replying }, .speaking, "the length of a reply still being written is not known")
    }

    func testSpeechTakesOverTheRunningReplyEvenInTheOpenPanelButNotFromARunningStep() {
        let running = WorkingStatus.tool("click", argument: "Clicking New page in Notion")
        var ended = running
        ended.finished = true
        for open in [false, true] {
            XCTAssertEqual(resolve { $0.speaking = true; $0.open = open; $0.responding = true }, .speaking, "open: \(open), no status yet")
            XCTAssertEqual(resolve { $0.speaking = true; $0.open = open; $0.responding = true; $0.status = .thinking }, .speaking)
            XCTAssertEqual(resolve { $0.speaking = true; $0.open = open; $0.responding = true; $0.status = .replying }, .speaking)
            XCTAssertEqual(resolve { $0.speaking = true; $0.open = open; $0.responding = true; $0.status = ended }, .speaking, "the step is over, the reply is what is said")
            XCTAssertEqual(resolve { $0.speaking = true; $0.open = open; $0.responding = true; $0.status = running }, .working, "narration spoken during a step keeps its line")
        }
        XCTAssertEqual(resolve { $0.speaking = true; $0.open = true }, .composer, "an open panel with nothing running keeps its composer")
    }

    func testListeningShowsWhileTheUserTalksEvenWhileRickIsSpeakingOrReplying() {
        XCTAssertEqual(resolve { $0.voice = .listening; $0.speaking = true; $0.responding = true; $0.status = .replying }, .listening(stop: false))
        XCTAssertEqual(resolve { $0.voice = .finishing; $0.responding = true; $0.status = .thinking }, .listening(stop: false))
    }

    func testNoStatusEverShowsTheOldWritingLabel() {
        let statuses: [WorkingStatus?] = [nil, .thinking, .replying, .tool("click", argument: "Clicking Save in Notes"), .tool("shell", argument: "run ls")]
        for status in statuses {
            for speaking in [false, true] {
                let state = resolve { $0.responding = true; $0.status = status; $0.speaking = speaking }
                XCTAssertNotEqual(state.spoken(), "Writing answer")
                XCTAssertNotEqual(state.spoken(detail: "x"), "Writing answer")
            }
        }
        XCTAssertEqual(PillState.replying.spoken(), "Replying")
    }

    func testACancelCountdownYieldsToVoiceAndApprovalsAndBeatsTheRunningReply() {
        let busy: (inout PillState.Inputs) -> Void = { $0.countdown = true; $0.responding = true; $0.status = .tool("shell", argument: "run ls -la") }
        XCTAssertEqual(resolve(busy), .countdown)
        XCTAssertEqual(resolve { busy(&$0); $0.approval = true }, .approval)
        XCTAssertEqual(resolve { busy(&$0); $0.voice = .listening }, .listening(stop: false))
        XCTAssertTrue(PillState.countdown.floatsWhenClosed)
        XCTAssertFalse(PillState.countdown.isCard)
    }

    func testOnlyDictationIsVoice() {
        let voice: [PillState] = [.listening(stop: true), .listening(stop: false), .preparing, .notice]
        let other: [PillState] = [.hidden, .composer, .thinking, .working, .replying, .latest(stop: true), .approval, .failure, .done, .reply("Hi"), .replyReady]
        XCTAssertTrue(voice.allSatisfy(\.isVoice))
        XCTAssertFalse(other.contains(where: \.isVoice))
    }

    // MARK: - Closed notch

    func testAClosedNotchFloatsWhatTheUserWatchesOrAnswersAndNothingElse() {
        let floats: [PillState] = [.listening(stop: true), .preparing, .notice, .thinking, .working, .replying, .approval, .failure, .done, .paused, .reply("Hi"), .replyReady]
        let stays: [PillState] = [.hidden, .composer, .latest(stop: true)]
        XCTAssertTrue(floats.allSatisfy(\.floatsWhenClosed))
        XCTAssertFalse(stays.contains(where: \.floatsWhenClosed))
    }

    func testOnlyARunningReplyEarnsADone() {
        XCTAssertEqual([PillState.thinking, .working, .replying].filter(\.isRunning).count, 3)
        XCTAssertFalse([PillState.approval, .failure, .done, .listening(stop: false)].contains(where: \.isRunning))
    }

    private func floating(_ pill: PillState, closed: Bool = true, voiceHere: Bool = false, otherOpen: Bool = false) -> PillState? {
        ClosedPill.floating(pill, closed: closed, voiceHere: voiceHere, otherOpen: otherOpen)
    }

    func testPresenceFollowsTheNotchTheHandleAndOtherDisplays() {
        XCTAssertEqual(floating(.thinking), .thinking)
        XCTAssertNil(floating(.composer))
        XCTAssertNil(floating(.thinking, closed: false), "the open panel holds it")
        XCTAssertEqual(floating(.approval), .approval, "a compact handle floats an approval too; it is never invisible")
        XCTAssertNil(floating(.thinking, otherOpen: true), "another display's panel already shows it")
        XCTAssertEqual(floating(.listening(stop: false), voiceHere: true, otherOpen: true), .listening(stop: false), "dictation stays on its own display")
    }

    private func closedPill() -> ClosedPill { ClosedPill(minimum: 0.2, idleSince: { 0 }) }

    func testACleanEndBecomesDoneThenGoes() async {
        let pill = closedPill()
        pill.follow(.replying, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true)
        XCTAssertEqual(pill.target, .done)
        await eventually("done holds then lets go") { pill.target == nil }
        XCTAssertEqual(pill.shown, .done, "the retract keeps showing Done")
    }

    func testALimitEndBecomesNeutralLimitedNotDone() async {
        let pill = closedPill()
        pill.follow(.replying, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: false, atLimit: true)
        XCTAssertEqual(pill.target, .limited)
        XCTAssertEqual(PillState.limited.spoken(), "Stopped at its limit")
        await eventually("limited holds then lets go") { pill.target == nil }
        let idle = closedPill()
        idle.follow(nil, finishedCleanly: false, atLimit: true)
        XCTAssertNil(idle.target, "nothing was running, so there is nothing to end")
    }

    func testACouldNotEndHoldsItsReasonNeutrallyAndNeverReplyReady() async {
        let pill = closedPill()
        pill.follow(.working, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true, answer: .couldNot("Notion never opened"))
        XCTAssertEqual(pill.target, .couldNot("Notion never opened"))
        XCTAssertEqual(PillState.couldNot("Notion never opened").spoken(), "Couldn’t finish: Notion never opened")
        XCTAssertEqual(PillState.couldNot(nil).spoken(), "Couldn’t finish")
        XCTAssertTrue(PillState.couldNot(nil).floatsWhenClosed)
        XCTAssertFalse(PillState.couldNot(nil).isAnswer || PillState.couldNot(nil).isChip)
        await eventually("could not holds then lets go") { pill.target == nil }
    }

    func testStopFailureAndOtherExitsSkipDone() {
        for from in [PillState.thinking, .approval, .failure, .listening(stop: false)] {
            let pill = closedPill()
            pill.follow(from, finishedCleanly: false)
            pill.follow(nil, finishedCleanly: from == .thinking ? false : true)
            XCTAssertNil(pill.target, "\(from) goes straight away")
        }
    }

    func testAnythingNewReplacesADoneAndItsTimerNeverFiresLater() async throws {
        let pill = closedPill()
        pill.follow(.thinking, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true)
        pill.follow(.listening(stop: false), finishedCleanly: false)
        XCTAssertEqual(pill.target, .listening(stop: false))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pill.target, .listening(stop: false), "the old hold must not clear the new pill")
    }

    func testAFinishedReplyHoldsWhatTheAnswerSaysAndCountsDown() async {
        let pill = ClosedPill(minimum: 0.2, userActive: { false })
        pill.follow(.replying, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true, answer: .reply("Opened Safari."))
        XCTAssertEqual(pill.target, .reply("Opened Safari."))
        await eventually("the countdown starts full") { pill.drain != nil }
        pill.follow(nil, finishedCleanly: false)
        XCTAssertNil(pill.target)
        XCTAssertNil(pill.drain, "an opened panel ends the countdown")
    }

    func testAReplyWithNoTextEarnsDoneAndAPointerHoldsTheCountdown() async throws {
        let pill = ClosedPill(minimum: 0.2, userActive: { false })
        pill.follow(.working, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true, answer: nil)
        XCTAssertEqual(pill.target, .done)
        let held = ClosedPill(minimum: 0.2, userActive: { false }, idleSince: { .infinity })
        held.pointerOver = true
        held.follow(.replying, finishedCleanly: false)
        held.follow(nil, finishedCleanly: true, answer: .replyReady)
        await eventually("counting") { held.drain != nil }
        try await Task.sleep(for: .seconds(0.5))
        XCTAssertEqual(held.drain, 1, "nothing drains while the pointer is over the notch or the pill")
        held.pointerOver = false
        await eventually("draining") { (held.drain ?? 1) < 1 }
    }

    private func ended(_ pill: ClosedPill) {
        pill.follow(.replying, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true)
    }

    func testAnEndedTurnHoldsItsMinimumEvenWhenTheUserIsAlreadyInteracting() async throws {
        let pill = ClosedPill(minimum: 0.5, userActive: { false }, idleSince: { 0 })
        ended(pill)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(pill.target, .done, "an interaction during the minimum does not count")
    }

    func testAnInteractionAfterTheMinimumClosesIt() async {
        let pill = ClosedPill(minimum: 0.3, userActive: { false }, idleSince: { 0 })
        ended(pill)
        await eventually("closes right after the minimum") { pill.target == nil }
    }

    func testAnInteractionBeforeTheTurnEndedNeverCloses() async throws {
        let start = Date()
        let pill = ClosedPill(minimum: 0.2, userActive: { false }, idleSince: { Date().timeIntervalSince(start) + 10 })
        ended(pill)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(pill.target, .done)
    }

    func testAHoveredPillIgnoresInteractionAndAnIdleOneFallsBack() async throws {
        let pill = ClosedPill(minimum: 0.2, userActive: { false }, idleSince: { 0.0 })
        pill.pointerOver = true
        ended(pill)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(pill.target, .done, "hover pauses the close")
        let idle = ClosedPill(minimum: 0.2, userActive: { false }, idleSince: { .infinity })
        idle.follow(.replying, finishedCleanly: false)
        idle.follow(nil, finishedCleanly: true, answer: .replyReady)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(idle.target, .replyReady, "without interaction it waits out its dwell")
    }

    func testASpokenReplyHoldsItsTextOnceTheSpeechEndsAndALongOneGoes() {
        let short = ClosedPill(userActive: { false })
        short.follow(.replying, finishedCleanly: false)
        short.follow(.speaking, finishedCleanly: false)
        short.follow(.reply("Opened Safari."), finishedCleanly: false)
        short.follow(nil, finishedCleanly: true, answer: .reply("Opened Safari."))
        XCTAssertEqual(short.target, .reply("Opened Safari."))
        let long = ClosedPill(userActive: { false })
        long.follow(.replying, finishedCleanly: false)
        long.follow(.speaking, finishedCleanly: false)
        long.follow(nil, finishedCleanly: true, answer: .replyReady)
        XCTAssertNil(long.target, "it was said aloud, so there is nothing to announce")
        let announcement = ClosedPill(userActive: { false })
        announcement.follow(.speaking, finishedCleanly: false)
        announcement.follow(nil, finishedCleanly: true, answer: .reply("An old reply"))
        XCTAssertNil(announcement.target, "speech that was not a run's reply never shows the chat's last one")
    }

    func testTheReadingTimeIsABeatPlusTimePerWordAndOnlyRepliesHaveOne() {
        XCTAssertEqual(ClosedPill.dwell(.reply("one two three")) ?? 0, ClosedPill.noticeSeconds + 3 * ClosedPill.secondsPerWord, accuracy: 1e-9)
        XCTAssertEqual(ClosedPill.dwell(.replyReady), ClosedPill.readySeconds)
        XCTAssertNil(ClosedPill.dwell(.done))
        XCTAssertGreaterThan(ClosedPill.idleSeconds, ClosedPill.minimumSeconds)
        XCTAssertGreaterThan(ClosedPill.busyStretch, 1)
        XCTAssertGreaterThan(ClosedPill.readySeconds, ClosedPill.hintDelay)
    }

    func testOnlyAShortPlainReplyIsShownInThePill() {
        func state(_ text: String, width: CGFloat = 504) -> PillState? { PillReply.state(for: Reply(text: text), maxWidth: width) }
        XCTAssertEqual(state("Opened Safari."), .reply("Opened Safari."))
        XCTAssertEqual(state("I opened **Safari** for you."), .reply("I opened **Safari** for you."))
        XCTAssertEqual(PillReply.plain("I opened **Safari**\nfor you."), "I opened Safari for you.")
        XCTAssertNil(state(""))
        XCTAssertEqual(state(String(repeating: "word ", count: 80)), .replyReady, "more than two lines")
        XCTAssertEqual(state("Here:\n- one\n- two"), .replyReady)
        XCTAssertEqual(state("Run `ls`."), .replyReady)
        XCTAssertEqual(state("1. First\n2. Second"), .replyReady)
        XCTAssertEqual(state("# Title"), .replyReady)
        XCTAssertEqual(state("| a | b |"), .replyReady)
        XCTAssertEqual(state("It costs 3.5 million."), .reply("It costs 3.5 million."), "a number with a point is not a list")
        XCTAssertEqual(state("Opened Safari.", width: 120), .replyReady, "the width the pill has sets how much is short")
    }

    func testAPillLeavingTheOpenSlotStartsAtRestInsteadOfDroppingFromTheNotch() {
        let drop = ComposerDetach()
        drop.rest()
        XCTAssertEqual(drop.progress, 1)
        XCTAssertTrue(drop.visible)
        XCTAssertTrue(drop.showing)
    }

    func testOpeningThePanelDuringDoneCancelsIt() async throws {
        let pill = closedPill()
        pill.follow(.replying, finishedCleanly: false)
        pill.follow(nil, finishedCleanly: true)
        pill.follow(nil, finishedCleanly: false)
        XCTAssertNil(pill.target)
        pill.follow(.approval, finishedCleanly: false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pill.target, .approval, "an approval arriving afterwards is not cleared by the cancelled hold")
    }

    func testARunThatHandsOverToAnApprovalAndBackNeverShowsDone() {
        let pill = closedPill()
        pill.follow(.working, finishedCleanly: false)
        pill.follow(.approval, finishedCleanly: false)
        pill.follow(.working, finishedCleanly: false)
        XCTAssertEqual(pill.target, .working)
    }

    // MARK: - Fit

    func testTheLargestPillIsThePanelBodyWidth() {
        let flare = 2 * NotchMetrics.cornerOpen.top
        XCTAssertEqual(PillFit.maxWidth(layoutWidth: 600), 600 - flare, "the composer's outer edges are the body's, whatever the panel's width")
        XCTAssertEqual(PillFit.maxWidth(layoutWidth: 480), 480 - flare)
        XCTAssertEqual(PillFit.maxWidth(layoutWidth: 10), NotchMetrics.composerButton, "never narrower than a button")
    }

    func testTheComposerKeepsItsRestingPill() {
        let size = PillFit.size(.composer, ideal: .zero, fieldHeight: 32, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(size.width, NotchComposer.pillWidth(in: 504))
        XCTAssertEqual(size.height, NotchMetrics.composerButton, "never shorter than a button")
        XCTAssertEqual(PillFit.size(.composer, ideal: .zero, fieldHeight: 90, maxWidth: 504, maxHeight: 400).height, 90, "a tall draft grows it")
    }

    func testEveryOneLineStateIsAsTallAsTheComposerRow() {
        XCTAssertEqual(PillFit.lineHeight, NotchMetrics.composerButton)
        XCTAssertEqual(NotchMetrics.composerButton, 48)
        XCTAssertEqual(NotchMetrics.composerRadius, NotchMetrics.composerButton / 2, "a capsule at one line, keeping that radius as a draft grows")
        XCTAssertEqual(NotchMetrics.cardRadius, 22, "a card keeps the status pill's corner, not the composer's")
        XCTAssertEqual(ComposerNSTextView.firstLineHeight, NotchMetrics.composerButton, accuracy: 0.5, "one line fills the row exactly")
        let working = PillFit.size(.working, ideal: CGSize(width: 180, height: 30), fieldHeight: 0, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(working.height, PillFit.size(.composer, ideal: .zero, fieldHeight: 0, maxWidth: 504, maxHeight: 400).height, "only the width changes between one-line states")
    }

    func testAStatusPillHugsItsContentAndNeverPassesTheComposer() {
        let hug = PillFit.size(.working, ideal: CGSize(width: 180, height: 30), fieldHeight: 0, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(hug.width, 180)
        XCTAssertEqual(hug.height, PillFit.lineHeight)
        let long = PillFit.size(.working, ideal: CGSize(width: 900, height: 30), fieldHeight: 0, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(long.width, 504, "only at the maximum does text truncate")
        let tiny = PillFit.size(.thinking, ideal: CGSize(width: 4, height: 4), fieldHeight: 0, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(tiny, CGSize(width: PillFit.lineHeight, height: PillFit.lineHeight))
    }

    func testAnApprovalCardSpansTheComposerAndStopsAtTheRoomTheCanvasLeaves() {
        let card = PillFit.size(.approval, ideal: CGSize(width: 480, height: 150), fieldHeight: 0, maxWidth: 504, maxHeight: 400)
        XCTAssertEqual(card, CGSize(width: 504, height: 150))
        XCTAssertEqual(PillFit.size(.approval, ideal: CGSize(width: 480, height: 5000), fieldHeight: 0, maxWidth: 504, maxHeight: 360).height, 360)
        XCTAssertEqual(PillFit.size(.approval, ideal: CGSize(width: 480, height: 5000), fieldHeight: 0, maxWidth: 504, maxHeight: 0).height,
                       PillFit.lineHeight, "no room still leaves a card that can be read by scrolling")
    }

    // MARK: - Measured text

    private func makeChat() throws -> ChatStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-pill-test-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
    }

    private func fitted(_ state: PillState, _ chat: ChatStore, escStops: Bool = false, pointerOver: Bool = false) -> CGSize {
        let host = NSHostingView(rootView: PillContent(state: state, chat: chat, voice: nil, width: 504, escStops: escStops, sizing: true, pointerOver: pointerOver).fixedSize())
        return host.fittingSize
    }

    private func textWidth(_ text: String) -> CGFloat {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).size().width
    }

    func testANoticeWithAnActionWidensThePillForItsButtonAndKeepsTheShortLine() async throws {
        let chat = try makeChat()
        func width(after event: TranscriptEvent) async -> CGFloat {
            let engine = FakeEngine()
            let voice = VoiceController(makeEngine: { engine }, send: { _ in true }, noticeDuration: .seconds(30))
            voice.begin()
            engine.emit(event)
            await eventually { voice.phase == .notice }
            return NSHostingView(rootView: PillContent(state: .notice, chat: chat, voice: voice, width: 504, sizing: true).fixedSize()).fittingSize.width
        }
        let plain = await width(after: .failed("Mic access off"))
        let withButton = await width(after: .failure(of: VoiceError.micDenied))
        XCTAssertGreaterThan(withButton, plain, "the button is part of what the hidden copy measures")
        XCTAssertLessThan(withButton, textWidth(VoiceError.micDenied.localizedDescription), "the short line, not the full sentence")
    }

    func testThinkingFitsInFullBesideStopWithItsPadding() throws {
        let width = fitted(.thinking, try makeChat()).width
        XCTAssertGreaterThan(width, textWidth("Thinking") + 2 * RickSpacing.lg, "the label, its glyph, Stop and the padding all fit")
        XCTAssertLessThan(width, 200)
    }

    func testThePillOffersNoStopWhileTheFinishedStatusIsHeld() throws {
        let chat = try makeChat()
        chat.beginWorking()
        let running = fitted(.thinking, chat, escStops: true).width
        chat.track(.turnEnded(status: .completed, outcome: .completed))
        XCTAssertNotNil(chat.foregroundStatus)
        XCTAssertLessThan(fitted(.thinking, chat, escStops: true).width, running - textWidth("Stop"))
    }

    func testAClosedPillReservesNoStopUntilThePointerIsOverIt() throws {
        let chat = try makeChat()
        chat.beginWorking()
        let rest = fitted(.thinking, chat).width
        XCTAssertGreaterThan(fitted(.thinking, chat, pointerOver: true).width, rest + textWidth("esc"), "hover grows the pill for Stop")
        XCTAssertEqual(fitted(.thinking, chat, escStops: true).width, fitted(.thinking, chat, pointerOver: true).width, accuracy: 0.5,
                       "where Esc works its keycap fills the same slot at rest")
    }

    func testAToolLabelWidensThePillWithItsRealText() throws {
        let chat = try makeChat()
        chat.beginWorking()
        let short = fitted(.working, chat).width
        chat.track(.toolStarted(name: "web", id: "1", argument: "search apple liquid glass design guidelines for notch apps"))
        let long = fitted(.working, chat).width
        XCTAssertGreaterThan(long, short)
        XCTAssertGreaterThan(long, textWidth("Searching the web: ") + 2 * RickSpacing.lg)
    }

    func testEveryOneLineStateFitsTheSharedHeightWithItsMark() throws {
        let chat = try makeChat()
        XCTAssertLessThanOrEqual(fitted(.latest(stop: true), chat).height, PillFit.lineHeight)
        for state in [PillState.thinking, .replying, .failure, .done, .speaking, .replyReady, .reply("Opened Safari."), .listening(stop: true)] {
            XCTAssertEqual(fitted(state, chat).height, PillFit.lineHeight, accuracy: 0.5, "Rick's mark fits the shared height: \(state)")
        }
    }

    func testAMarkOnlySpeakingPillIsAsWideAsItIsTall() throws {
        XCTAssertEqual(fitted(.speaking, try makeChat()).width, PillFit.lineHeight, accuracy: 0.5)
    }

    func testAnApprovalCardKeepsItsButtonsOnScreenWhenTheRoomIsShort() async throws {
        let presenter = InlineApprovalPresenter()
        let detail = (1...30).map { "line \($0) of the exact command" }.joined(separator: "\n")
        let long = "Run a command that does something quite long and wraps onto several lines of text in the first line of the request"
        Task { _ = await presenter.present(ApprovalRequest(tool: "shell", action: "run", summary: long + "\n" + detail, risk: .reversibleWrite)) }
        try await Task.sleep(for: .milliseconds(100))
        let pending = try XCTUnwrap(presenter.current)
        let room: CGFloat = 114
        let host = NSHostingView(rootView: ZStack { PillApproval(pending: pending, approvals: presenter) }
            .frame(width: 504, height: room).clipped().background(Color.black).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: 504, height: room)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / 504
        func lit(_ x: ClosedRange<CGFloat>, _ y: ClosedRange<CGFloat>, where test: (NSColor) -> Bool) -> Int {
            var count = 0
            for px in Int(x.lowerBound * scale)...Int(x.upperBound * scale) {
                for py in Int(y.lowerBound * scale)...Int(y.upperBound * scale) {
                    if let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB), test(color) { count += 1 }
                }
            }
            return count
        }
        func bright(_ color: NSColor) -> Bool { (color.redComponent + color.greenComponent + color.blueComponent) / 3 > 0.2 }
        XCTAssertGreaterThan(lit(10...80, 88...110, where: bright), 100, "Deny sits whole at the bottom")
        XCTAssertGreaterThan(lit(400...500, 88...110, where: bright), 100, "Allow sits whole at the bottom")
        XCTAssertGreaterThan(lit(10...100, 4...22, where: bright), 50, "the tool name is not scrolled off the top")
    }

    // MARK: - What VoiceOver says

    func testEveryStateHasOneSpokenNameAndTheControlsSpeakForThemselves() {
        let named: [(PillState, String)] = [(.listening(stop: true), "Listening"), (.listening(stop: false), "Listening"), (.preparing, "Getting ready…"), (.notice, "Notice"),
                                            (.thinking, "Thinking"), (.working, "Working"), (.replying, "Replying"), (.speaking, "Speaking"), (.failure, "Couldn’t finish"), (.done, "Done")]
        for (state, name) in named { XCTAssertEqual(state.spoken(), name, "\(state)") }
        for state in [PillState.hidden, .composer, .approval, .latest(stop: true), .latest(stop: false)] {
            XCTAssertNil(state.spoken(), "\(state)")
        }
    }

    func testLiveDetailReplacesTheNameAndTheNameStaysPutWhileItChanges() {
        XCTAssertEqual(PillState.working.spoken(detail: "Searching the web: apple"), "Searching the web: apple")
        XCTAssertEqual(PillState.preparing.spoken(detail: "Preparing speech model 40%"), "Preparing speech model 40%")
        XCTAssertEqual(PillState.notice.spoken(detail: "Didn’t catch that."), "Didn’t catch that.")
        XCTAssertEqual(PillState.thinking.spoken(detail: "ignored"), "Thinking", "the other states carry no detail")
        XCTAssertEqual(PillState.working.spoken(), PillState.working.spoken(), "a new tool is not a new state, so nothing is announced for it")
    }

    // MARK: - Keys and clicks reach the real actions

    /// Clicks across the pill's midline until `done`: its buttons are wherever its own hit testing puts them. Returns whether `done` came true.
    private func clickAcross(_ window: NSWindow, fromRight: Bool = false, until done: () -> Bool) async throws -> Bool {
        let bounds = try XCTUnwrap(window.contentView?.bounds)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let xs = stride(from: 2, to: bounds.width, by: 4).map { fromRight ? bounds.width - $0 : $0 }
        for x in xs {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: bounds.midY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                window.sendEvent(try XCTUnwrap(event))
            }
            try await Task.sleep(for: .milliseconds(5))
            if done() { return true }
        }
        return false
    }

    private func hosted(_ view: some View, width: CGFloat = 504, height: CGFloat = 200) -> (NSView, NSWindow) {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func key(_ code: UInt16, _ characters: String, repeating: Bool = false, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code))
    }

    func testTheClosedPillsStopReachesInterruptAndDeniesWhatIsWaiting() async throws {
        let chat = try makeChat()
        let waiting = Task { await chat.core.approvals.present(ApprovalRequest(tool: "calendar", action: "create", summary: "Add an event", risk: .reversibleWrite)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(chat.core.approvals.current)
        chat.beginWorking()
        let (_, window) = hosted(PillContent(state: .thinking, chat: chat, voice: nil, width: 504, hovering: true), height: PillFit.lineHeight)
        let stopped = try await clickAcross(window, fromRight: true) { chat.core.approvals.current == nil }
        XCTAssertTrue(stopped, "Hovering swaps the esc keycap for Stop, which is ChatStore.interrupt, which denies what is waiting")
        waiting.cancel()
        let decision = await waiting.value
        XCTAssertEqual(decision, .deny)
    }

    func testStopStaysAtTheTrailingEdgeWhileAReplyStreamsUnderTheHoverNoMatterHowMuchHasShown() async throws {
        let width: CGFloat = 504
        var reach: [CGFloat] = []
        for text in ["Sure", "Sure, here is a longer reply that streams in"] {
            let chat = try makeChat()
            let waiting = Task { await chat.core.approvals.present(ApprovalRequest(tool: "calendar", action: "create", summary: "Add an event", risk: .reversibleWrite)) }
            try await Task.sleep(for: .milliseconds(50))
            chat.beginWorking()
            let (_, window) = hosted(PillContent(state: .reply(text), chat: chat, voice: nil, width: width, hovering: true), width: width, height: PillFit.lineHeight)
            var tries = 0
            let stopped = try await clickAcross(window, fromRight: true) { tries += 1; return chat.core.approvals.current == nil }
            XCTAssertTrue(stopped)
            reach.append(CGFloat(2 + 4 * (tries - 1)))
            waiting.cancel()
            _ = await waiting.value
        }
        XCTAssertEqual(reach[0], reach[1], accuracy: 4, "Stop is as far from the trailing edge for short text as for long")
        XCTAssertLessThan(reach[0], 2 * RickSpacing.lg + textWidth("esc"), "and that is the trailing edge, not the end of the text")
    }

    func testResumeOnThePausedPillLiftsTheChatHoldAtOnceEvenOnAClosedNotchsPill() async throws {
        let chat = try makeChat()
        var opened = 0
        let handlers: [(() -> Void)?] = [nil, { opened += 1 }]
        for onOpen in handlers {
            TaskControl.shared.pause(TaskControl.chat, .hand)
            defer { TaskControl.shared.release(TaskControl.chat) }
            let (_, window) = hosted(PillContent(state: .paused, chat: chat, voice: nil, width: 504, onOpen: onOpen), height: PillFit.lineHeight)
            let resumed = try await clickAcross(window, fromRight: true) { TaskControl.shared.hold(for: TaskControl.chat) == nil }
            XCTAssertTrue(resumed, "Resume is a button of its own beside the label that opens the panel")
        }
        XCTAssertEqual(opened, 0, "the clicks that lifted the hold never fell on the label")
    }

    func testStopOnThePausedPillEndsTheRunAndDropsTheHold() async throws {
        let chat = try makeChat()
        chat.beginWorking()
        var interrupted = false
        chat.onInterrupt = { interrupted = true }
        TaskControl.shared.pause(TaskControl.chat, .hand)
        defer { TaskControl.shared.release(TaskControl.chat) }
        let (_, window) = hosted(PillContent(state: .paused, chat: chat, voice: nil, width: 504, onOpen: {}), height: PillFit.lineHeight)
        let stopped = try await clickAcross(window, fromRight: true) { interrupted }
        XCTAssertTrue(stopped)
        XCTAssertNil(TaskControl.shared.hold(for: TaskControl.chat), "a hold does not outlive the turn it stopped, or the next turn would wait at its first tool call")
    }

    func testRetryOnTheFailurePillRunsTheLastMessageAgain() async throws {
        let chat = try makeChat()
        let segment = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("Try me")], status: .complete)
        chat.continueConversation(segmentID: segment)
        await chat.finishPendingResponse()
        chat.errorText = "Model failed"
        XCTAssertTrue(chat.showsFailure)
        let before = chat.runID
        let (_, window) = hosted(PillContent(state: .failure, chat: chat, voice: nil, width: 504), height: PillFit.lineHeight)
        let retried = try await clickAcross(window) { chat.runID == before + 1 || chat.errorText != "Model failed" }
        XCTAssertTrue(retried, "retryLast ran, so a run started or the missing model was reported")
        chat.interrupt()
        await chat.finishPendingResponse()
    }

    func testReturnAllowsAndEscapeDeniesOnlyOnAKeyPanel() async throws {
        let presenter = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        let request = ApprovalRequest(tool: "calendar", action: "create", summary: "Add an event", risk: .reversibleWrite)
        let first = Task { await presenter.present(request) }
        try await Task.sleep(for: .milliseconds(50))
        let (host, window) = hosted(PillApproval(pending: try XCTUnwrap(presenter.current), approvals: presenter))
        _ = host
        XCTAssertTrue(window.performKeyEquivalent(with: try key(36, "\r", in: window)))
        let firstDecision = await first.value
        XCTAssertEqual(firstDecision, .allowOnce)

        let second = Task { await presenter.present(request) }
        try await Task.sleep(for: .milliseconds(50))
        let (_, other) = hosted(PillApproval(pending: try XCTUnwrap(presenter.current), approvals: presenter))
        XCTAssertTrue(other.performKeyEquivalent(with: try key(53, "\u{1b}", in: other)))
        let secondDecision = await second.value
        XCTAssertEqual(secondDecision, .deny)
    }

    func testReturnNeverAllowsHighRiskAndAHeldKeyNeverAllows() async throws {
        let presenter = InlineApprovalPresenter(armingDelay: .seconds(30))
        let risky = Task { await presenter.present(ApprovalRequest(tool: "shell", action: "run", summary: "Run it", risk: .system)) }
        try await Task.sleep(for: .milliseconds(50))
        let (_, window) = hosted(PillApproval(pending: try XCTUnwrap(presenter.current), approvals: presenter))
        XCTAssertFalse(presenter.isArmed)
        _ = window.performKeyEquivalent(with: try key(36, "\r", in: window))
        XCTAssertNotNil(presenter.current, "Return does nothing while a high-risk card is arming")
        presenter.cancelAll()
        let decision = await risky.value
        XCTAssertEqual(decision, .deny)

        let armed = InlineApprovalPresenter(armingDelay: .zero, advanceDelay: .zero)
        let armedRisky = Task { await armed.present(ApprovalRequest(tool: "shell", action: "run", summary: "Run it", risk: .system)) }
        try await Task.sleep(for: .milliseconds(50))
        let (_, armedWindow) = hosted(PillApproval(pending: try XCTUnwrap(armed.current), approvals: armed))
        XCTAssertTrue(armed.isArmed)
        XCTAssertFalse(armedWindow.performKeyEquivalent(with: try key(36, "\r", in: armedWindow)))
        XCTAssertNotNil(armed.current, "Return never allows a high-risk card, even once it is armed")
        XCTAssertTrue(armedWindow.performKeyEquivalent(with: try key(53, "\u{1b}", in: armedWindow)), "Escape still denies it")
        let armedDecision = await armedRisky.value
        XCTAssertEqual(armedDecision, .deny)

        let held = try key(36, "\r", repeating: true, in: window)
        XCTAssertTrue(PillApproval.isHeldKey(held))
        XCTAssertFalse(PillApproval.isHeldKey(try key(36, "\r", in: window)))
        XCTAssertFalse(PillApproval.isHeldKey(nil), "a click is not a held key")
    }

    // MARK: - Background tasks

    func testATasksQuestionWinsOverBrowsingAndTheRunningReplyButNotOverAnApprovalOrVoice() {
        XCTAssertEqual(resolve { $0.question = true; $0.scrolledUp = true; $0.responding = true; $0.status = .thinking }, .question)
        XCTAssertEqual(resolve { $0.question = true; $0.tab = .settings }, .question)
        XCTAssertEqual(resolve { $0.question = true; $0.approval = true }, .approval)
        XCTAssertEqual(resolve { $0.question = true; $0.voice = .listening }, .listening(stop: false))
    }

    func testAFinishedTaskShowsOnlyWhenNothingElseHoldsThePill() {
        XCTAssertEqual(resolve { $0.taskDone = true }, .taskDone)
        XCTAssertEqual(resolve { $0.taskDone = true; $0.failed = true }, .failure)
        XCTAssertEqual(resolve { $0.taskDone = true; $0.responding = true }, .thinking)
        XCTAssertEqual(resolve { $0.taskDone = true; $0.tab = .settings }, .hidden)
        XCTAssertEqual(resolve { $0.taskDone = false }, .composer, "an open panel passes false, so it keeps the composer")
    }

    func testTheNewStatesFloatOnAClosedNotchAndOnlyTheQuestionIsACard() {
        XCTAssertTrue(PillState.question.floatsWhenClosed && PillState.taskDone.floatsWhenClosed)
        XCTAssertTrue(PillState.question.isCard && PillState.approval.isCard)
        XCTAssertFalse(PillState.taskDone.isCard || PillState.composer.isCard)
        XCTAssertNil(PillState.question.spoken(), "the card's own controls speak")
        XCTAssertEqual(PillState.taskDone.spoken(detail: "Task done: Sort files"), "Task done: Sort files")
        XCTAssertEqual(PillState.taskDone.spoken(), "Task done")
    }

    func testAQuestionIsSizedLikeAnApprovalCard() {
        let ideal = CGSize(width: 120, height: 200)
        XCTAssertEqual(PillFit.size(.question, ideal: ideal, fieldHeight: 30, maxWidth: 500, maxHeight: 400), PillFit.size(.approval, ideal: ideal, fieldHeight: 30, maxWidth: 500, maxHeight: 400))
        XCTAssertEqual(PillFit.size(.question, ideal: ideal, fieldHeight: 30, maxWidth: 500, maxHeight: 150).height, 150)
    }

    // MARK: - The clock

    func testTheClockLandsEverythingAtThreeHundredFortyMilliseconds() {
        typealias Pill = RickMotion.Pill
        XCTAssertEqual(Pill.fadeOut, 0.09)
        XCTAssertEqual(Pill.morph, 0.25)
        XCTAssertEqual(Pill.fadeIn, 0.12)
        XCTAssertEqual(Pill.total, 0.34, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(Pill.fadeIn, Pill.morph, "the content returns while the shape is still settling")
        XCTAssertEqual(AttachCard.settleTime, .seconds(Pill.total), "the sheet keeps drawing until the clock has run")
    }

    func testAFailurePillNamesTheCauseShortly() {
        XCTAssertNil(PillState.failureCause(nil))
        XCTAssertNil(PillState.failureCause("  "))
        XCTAssertEqual(PillState.failureCause("The model is offline. Check your connection.\nDetails"), "The model is offline")
        XCTAssertEqual(PillState.failureCause(String(repeating: "a", count: 200))?.count, 60)
        XCTAssertEqual(PillState.failure.spoken(detail: "Offline"), "Couldn’t finish: Offline")
        XCTAssertEqual(PillState.failure.spoken(), "Couldn’t finish")
    }
}
