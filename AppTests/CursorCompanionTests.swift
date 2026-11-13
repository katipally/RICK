@testable import Rick
import RHome
import RTools
import XCTest

@MainActor
final class CursorCompanionTests: XCTestCase {
    private func state(ready: Bool = true, voice: VoiceController.Phase = .idle, responding: Bool = false, spoken: Bool = true, speaking: Bool = false) -> CompanionState? {
        CompanionState.resolve(voiceReady: ready, voice: voice, responding: responding, spokenTurn: spoken, speaking: speaking)
    }

    func testItShowsOnlyForAVoiceTurnWithVoiceOn() {
        XCTAssertNil(state())
        XCTAssertNil(state(ready: false, voice: .listening, responding: true, speaking: true))
        XCTAssertEqual(state(voice: .listening), .listening)
        XCTAssertEqual(state(voice: .preparing), .listening)
        XCTAssertEqual(state(voice: .finishing, responding: true), .listening)
        XCTAssertEqual(state(responding: true), .thinking)
        XCTAssertNil(state(responding: true, spoken: false), "a typed question does not summon it")
        XCTAssertEqual(state(responding: true, speaking: true), .speaking)
        XCTAssertNil(state(spoken: false, speaking: true), "an announcement being read does not summon it")
        XCTAssertNil(state(voice: .idle, responding: true, spoken: false, speaking: true), "typed turns leave it hidden while idle")
        XCTAssertEqual(state(voice: .listening, spoken: false), .listening, "hearing the person always shows it")
        XCTAssertNil(state(voice: .notice))
    }

    func testItSitsBesideTheMouseAndStaysOnTheDisplayHoldingIt() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900), side = CGRect(x: 1440, y: -200, width: 1920, height: 1080)
        let size = CompanionPlacement.size
        XCTAssertEqual(CompanionPlacement.origin(mouse: CGPoint(x: 500, y: 500), screens: [main, side])?.x ?? 0, 516, accuracy: 0.01)
        let corner = CompanionPlacement.origin(mouse: CGPoint(x: 1439, y: 1), screens: [main, side])
        XCTAssertEqual(corner?.x ?? 0, main.maxX - size, accuracy: 0.01, "the dot does not spill onto the next display")
        XCTAssertGreaterThanOrEqual(corner?.y ?? -1, main.minY)
        XCTAssertNil(CompanionPlacement.origin(mouse: .zero, screens: []))
    }

    func testQuartzPointsFlipAgainstThePrimaryHeight() {
        XCTAssertEqual(CompanionPlacement.cocoa(fromQuartz: CGPoint(x: 10, y: 100), primaryHeight: 900), CGPoint(x: 10, y: 800))
    }

    func testOnlyMeetingReminderAndFollowUpPillsAreRead() {
        func line(_ kind: Suggestion.Kind, _ title: String = "Standup in 5 minutes") -> String? { SpokenProactive.line(for: Suggestion(id: "x", kind: kind, title: title)) }
        for kind in [Suggestion.Kind.meeting, .reminder, .followUp] { XCTAssertEqual(line(kind), "Standup in 5 minutes", "\(kind)") }
        for kind in [Suggestion.Kind.memory, .sideChat, .routine, .promise, .other] { XCTAssertNil(line(kind), "\(kind)") }
        XCTAssertEqual(line(.reminder, SystemTool.timerPrefix + "Tea"), "Timer done: Tea")
        XCTAssertTrue(SpokenProactive.isTimer(Suggestion(id: "x", kind: .reminder, title: SystemTool.timerPrefix + "Tea")))
        XCTAssertFalse(SpokenProactive.isTimer(Suggestion(id: "x", kind: .reminder, title: "Call the vet")))
    }
}
