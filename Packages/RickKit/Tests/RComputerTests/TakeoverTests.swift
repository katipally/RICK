import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer

@MainActor
struct TakeoverTests {
    private let control = TaskControl()
    private var takeover: Takeover { Takeover(control: control, host: DriverHost(), listens: { false }) }

    @Test func aBackgroundTurnPausesOnlyForAKeyOrClickAimedAtItsAppsAndAForegroundOneForAnyInput() {
        let background = Takeover.Drive(holder: TaskControl.chat, pids: [7])
        #expect(Takeover.takesOver(.key(target: 7), background) && Takeover.takesOver(.click(owner: 7), background))
        #expect(!Takeover.takesOver(.key(target: 8), background) && !Takeover.takesOver(.click(owner: 8), background))
        #expect(Takeover.takesOver(.click(owner: nil), background), "a click whose window cannot be told counts")
        #expect(!Takeover.takesOver(.move, background) && !Takeover.takesOver(.scroll, background), "the person's own pointer is not Rick's in the background")
        let foreground = Takeover.Drive(holder: TaskControl.chat, pids: [7], foreground: true)
        for input: Takeover.Input in [.key(target: 8), .click(owner: 8), .move, .scroll] { #expect(Takeover.takesOver(input, foreground), "\(input)") }
    }

    @Test func aTakeoverHoldsTheTurnByHandOnceAndCountsOnce() {
        let takeover = self.takeover
        #expect(takeover.drive(UUID(), holder: TaskControl.chat, pid: 7, foreground: false) == false, "no Input Monitoring, so nothing can pause")
        takeover.pause(for: .key(target: 8))
        #expect(control.hold(for: TaskControl.chat) == nil && takeover.generation == 0)
        takeover.pause(for: .key(target: 7))
        #expect(control.hold(for: TaskControl.chat)?.reason == .hand && takeover.generation == 1)
        takeover.pause(for: .click(owner: 7))
        #expect(takeover.generation == 1, "an input while already held is not a second takeover")
    }

    @Test func aForegroundActMakesTheWholeTurnForeground() {
        let takeover = self.takeover, id = UUID()
        takeover.drive(id, holder: TaskControl.chat, pid: 7, foreground: true)
        takeover.drive(id, holder: TaskControl.chat, pid: 7, foreground: false)
        takeover.pause(for: .move)
        #expect(control.hold(for: TaskControl.chat)?.reason == .hand)
    }

    @Test func inputMadeBeforeTheTurnFirstActedNeverPausesIt() {
        let takeover = self.takeover
        let before = ContinuousClock.now - .seconds(1)
        takeover.drive(UUID(), holder: TaskControl.chat, pid: 7, foreground: true)
        takeover.pause(for: .key(target: 7), at: before)
        #expect(control.hold(for: TaskControl.chat) == nil && takeover.generation == 0, "a queued input of the turn before")
        takeover.pause(for: .key(target: 7))
        #expect(control.hold(for: TaskControl.chat)?.reason == .hand)
        control.release(TaskControl.chat)
    }

    @Test func whileItsCardWaitsATurnIsTakenOverOnlyByAKeyTypedIntoItsApps() {
        let takeover = self.takeover, id = UUID()
        takeover.drive(id, holder: TaskControl.chat, pid: 7, foreground: true)
        takeover.asking(id, true)
        for input: Takeover.Input in [.move, .scroll, .click(owner: 7), .click(owner: nil), .key(target: 8), .key(target: nil)] { takeover.pause(for: input) }
        #expect(control.hold(for: TaskControl.chat) == nil && takeover.generation == 0)
        takeover.pause(for: .key(target: 7))
        #expect(control.hold(for: TaskControl.chat)?.reason == .hand)
        control.release(TaskControl.chat)
        takeover.asking(id, false)
        takeover.pause(for: .move)
        #expect(takeover.generation == 2)
        control.release(TaskControl.chat)
    }

    @Test func handTravelCountsABurstAndForgetsAPause() {
        var travel = HandTravel()
        let start = ContinuousClock.now
        let burst = [travel.add(2, at: start), travel.add(1, at: start + .milliseconds(100)), travel.add(2, at: start + .milliseconds(200))]
        #expect(burst == [false, true, false])
        let afterPause = travel.add(2, at: start + .seconds(1))
        #expect(!afterPause, "the sum starts again after a quiet stretch")
    }

    @Test func endingTheTurnLiftsItsHandHoldButNotTakeOverOrAnotherTurnsHold() {
        let takeover = self.takeover, first = UUID(), second = UUID()
        takeover.drive(first, holder: TaskControl.chat, pid: 7, foreground: false)
        takeover.drive(second, holder: TaskControl.chat, pid: 9, foreground: false)
        takeover.pause(for: .key(target: 7))
        takeover.end(first)
        #expect(control.hold(for: TaskControl.chat) != nil, "the other turn under the same holder is still paused")
        takeover.end(second)
        #expect(control.hold(for: TaskControl.chat) == nil, "a hand hold does not outlive its turn, or the next turn would wait at its first call")
        takeover.drive(first, holder: TaskControl.chat, pid: 7, foreground: false)
        control.pause(TaskControl.chat, .person)
        takeover.end(first)
        #expect(control.hold(for: TaskControl.chat)?.reason == .person)
        control.release(TaskControl.chat)
    }

    @Test func thePersonsHandOverTheIPhonesControlIsToldOnceAndEndsTheWatch() {
        let takeover = self.takeover, hands = OSAllocatedUnfairLock(initialState: 0)
        #expect(takeover.watchRemote { hands.withLock { $0 += 1 } } == false, "no Input Monitoring, so nothing can watch")
        takeover.noteRemoteInput()
        #expect(takeover.generation == 1)
        takeover.pause(for: .key(target: 8))
        takeover.pause(for: .move)
        takeover.pause(for: .scroll)
        #expect(hands.withLock { $0 } == 1)
        #expect(takeover.generation == 2, "the first input is the takeover and the rest find nothing to take")
        takeover.unwatchRemote()
        takeover.watchRemote { hands.withLock { $0 += 10 } }
        takeover.pause(for: .move)
        #expect(hands.withLock { $0 } == 11)
        takeover.unwatchRemote()
        takeover.pause(for: .move)
        #expect(hands.withLock { $0 } == 11)
    }

    @Test func aCallCutShortByATakeoverAnswersThatTheUserTookOverAndAStopStillThrows() async throws {
        let takeover = self.takeover
        takeover.drive(UUID(), holder: TaskControl.chat, pid: 7, foreground: false)
        let cut = try await takeover.watching("click") { takeover.pause(for: .key(target: 7)); throw CancellationError() }
        #expect(DriverRender.fields(of: cut)["error_code"] == .string("user_took_over") && !DriverRender.succeeded(cut))
        control.release(TaskControl.chat)
        let finished = try await takeover.watching("click") { takeover.pause(for: .key(target: 7)); return .object(["structuredContent": .object(["effect": .string("confirmed")])]) }
        #expect(DriverRender.succeeded(finished) && finished["content"]?.array?.last?["text"]?.string == Takeover.tookOverAfter)
        await #expect(throws: CancellationError.self) { _ = try await takeover.watching("click") { throw CancellationError() } }
        await #expect(throws: CancellationError.self) { _ = try await takeover.watching("get_window_state") { takeover.pause(for: .key(target: 7)); throw CancellationError() } }
        control.release(TaskControl.chat)
    }
}
