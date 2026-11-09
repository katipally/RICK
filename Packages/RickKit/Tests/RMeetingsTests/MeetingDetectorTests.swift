import Foundation
import Synchronization
import Testing
@testable import RMeetings

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func app(_ bundleID: String) -> MeetingApps.App { MeetingApps.match(bundleID)! }

private func events(_ signals: [MeetingSignal]) -> [MeetingCandidate] {
    signals.compactMap { if case .started(let candidate) = $0 { candidate } else { nil } }
}

@Test func aCallAppPromptsAloneOnlyAfterHoldingTheMicrophoneForTheStableSpan() {
    var state = DetectorState()
    let zoom = app("us.zoom.xos")
    #expect(state.step(now: t0, inputs: [zoom], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 4, inputs: [zoom], events: [], url: { nil }).isEmpty)
    let started = events(state.step(now: t0 + 5, inputs: [zoom], events: [], url: { nil }))
    #expect(started.map(\.source) == [.callApp] && started.first?.bundleID == "us.zoom.xos")
    #expect(state.step(now: t0 + 60, inputs: [zoom], events: [], url: { nil }).isEmpty)
}

@Test func letGoOfTheMicrophoneReArmsTheApp() {
    var state = DetectorState()
    let teams = app("com.microsoft.teams2")
    _ = state.step(now: t0, inputs: [teams], events: [], url: { nil })
    #expect(events(state.step(now: t0 + 5, inputs: [teams], events: [], url: { nil })).count == 1)
    _ = state.step(now: t0 + 10, inputs: [], events: [], url: { nil })
    _ = state.step(now: t0 + 11, inputs: [teams], events: [], url: { nil })
    #expect(events(state.step(now: t0 + 16, inputs: [teams], events: [], url: { nil })).count == 1)
}

@Test func helperProcessesOfACallAppMatchTheApp() {
    #expect(MeetingApps.match("com.microsoft.teams2.helper")?.name == "Teams")
    #expect(MeetingApps.match("us.zoom.xos")?.isBrowser == false)
    #expect(MeetingApps.match("com.google.Chrome.helper")?.isBrowser == true)
    #expect(MeetingApps.match("com.example.Other") == nil)
    #expect(MeetingApps.match("") == nil)
}

@Test func aBrowserNeedsASecondSignalAndAnUnrelatedAddressIsNotOne() {
    var state = DetectorState()
    let chrome = app("com.google.Chrome")
    _ = state.step(now: t0, inputs: [chrome], events: [], url: { nil })
    #expect(state.step(now: t0 + 6, inputs: [chrome], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 12, inputs: [chrome], events: [], url: { URL(string: "https://www.google.com/search?q=weather") }).isEmpty)
    let started = events(state.step(now: t0 + 18, inputs: [chrome], events: [], url: { URL(string: "https://meet.google.com/abc-defg-hij") }))
    #expect(started.map(\.source) == [.browser])
}

@Test func aLiveCalendarLinkPromptsWithoutAnAddressAndTheBrowserThenOffersTheCallItself() {
    var state = DetectorState()
    let chrome = app("com.google.Chrome")
    let event = UpcomingEvent(id: "e1", title: "Standup", start: t0 - 60, end: t0 + 1800, location: "https://zoom.us/j/123456")
    let started = events(state.step(now: t0, inputs: [chrome], events: [event], url: { nil }))
    #expect(started.count == 1 && started.first?.eventID == "e1" && started.first?.title == "Standup" && started.first?.source == .calendar)
    let call = events(state.step(now: t0 + 5, inputs: [chrome], events: [event], url: { nil }))
    #expect(call.map(\.source) == [.browser] && call.first?.eventID == "e1" && call.first?.bundleID == "com.google.Chrome")
    #expect(state.step(now: t0 + 10, inputs: [chrome], events: [event], url: { nil }).isEmpty)
}

@Test func aCallThatStartsAfterTheCalendarOfferWasMissedIsStillOffered() {
    var state = DetectorState()
    let zoom = app("us.zoom.xos")
    let event = UpcomingEvent(id: "e", title: "Sync", start: t0 + 300, end: t0 + 2100, location: "https://zoom.us/j/9")
    #expect(state.step(now: t0, inputs: [], events: [event], url: { nil }).isEmpty)
    #expect(events(state.step(now: t0 + 180, inputs: [], events: [event], url: { nil })).map(\.source) == [.calendar])
    _ = state.step(now: t0 + 400, inputs: [zoom], events: [event], url: { nil })
    let call = events(state.step(now: t0 + 405, inputs: [zoom], events: [event], url: { nil }))
    #expect(call.map(\.source) == [.callApp] && call.first?.eventID == "e")
}

@Test func aBrowserWhoseAddressCannotBeReadCountsOnlyAfterTheLongerSpan() {
    var state = DetectorState()
    let brave = app("com.brave.Browser.helper")
    _ = state.step(now: t0, inputs: [brave], events: [], url: { nil })
    #expect(state.step(now: t0 + 19, inputs: [brave], events: [], url: { nil }).isEmpty)
    #expect(events(state.step(now: t0 + 20, inputs: [brave], events: [], url: { nil })).map(\.bundleID) == ["com.brave.Browser"])
}

@Test func aBrowserShowingAnotherPageNeverCountsHoweverLongItHoldsTheMicrophone() {
    var state = DetectorState()
    let chrome = app("com.google.Chrome")
    let other = { URL(string: "https://chatgpt.com/") }
    _ = state.step(now: t0, inputs: [chrome], events: [], url: other)
    for second in stride(from: 5.0, through: 120, by: 5) { #expect(state.step(now: t0 + second, inputs: [chrome], events: [], url: other).isEmpty) }
}

@Test func anEventWithoutALinkOrAnAllDayEventNeverPromptsByItself() {
    var state = DetectorState()
    let plain = UpcomingEvent(id: "p", title: "Lunch", start: t0, end: t0 + 3600, location: "Cafe")
    let allDay = UpcomingEvent(id: "a", title: "Holiday", start: t0, end: t0 + 86_400, allDay: true, location: "https://zoom.us/j/1")
    #expect(state.step(now: t0 + 5, inputs: [], events: [plain, allDay], url: { nil }).isEmpty)
}

@Test func aLinkedEventPromptsOnceFromTwoMinutesBeforeItStarts() {
    var state = DetectorState()
    let event = UpcomingEvent(id: "e", title: "Review", start: t0 + 300, end: t0 + 2100, notes: "Join: https://teams.microsoft.com/l/meetup-join/abc")
    #expect(state.step(now: t0 + 100, inputs: [], events: [event], url: { nil }).isEmpty)
    #expect(events(state.step(now: t0 + 180, inputs: [], events: [event], url: { nil })).map(\.source) == [.calendar])
    #expect(state.step(now: t0 + 200, inputs: [], events: [event], url: { nil }).isEmpty)
}

@Test func aCallAppDuringALinkedEventPromptsOnceNotTwice() {
    var state = DetectorState()
    let zoom = app("us.zoom.xos")
    let event = UpcomingEvent(id: "e", title: "Sync", start: t0 - 30, end: t0 + 1800, location: "https://zoom.us/j/9")
    _ = state.step(now: t0 - 10, inputs: [zoom], events: [], url: { nil })
    let first = events(state.step(now: t0, inputs: [zoom], events: [event], url: { nil }))
    #expect(first.count == 1 && first.first?.eventID == "e" && first.first?.source == .callApp)
    #expect(state.step(now: t0 + 5, inputs: [zoom], events: [event], url: { nil }).isEmpty)
}

@Test func trackedCallEndsAfterTheReleaseGraceAndAMuteBlipDoesNot() {
    var state = DetectorState()
    let zoom = app("us.zoom.xos")
    state.track(MeetingCandidate(source: .callApp, appName: "Zoom", bundleID: "us.zoom.xos", title: "t", eventID: nil, eventEnd: nil))
    #expect(state.step(now: t0, inputs: [], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 19, inputs: [], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 21, inputs: [zoom], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 30, inputs: [], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 50, inputs: [], events: [], url: { nil }) == [.ended(.appReleased)])
    #expect(state.step(now: t0 + 90, inputs: [], events: [], url: { nil }).isEmpty)
}

@Test func aCalendarCandidateEndsWhenItsEventDoes() {
    var state = DetectorState()
    state.track(MeetingCandidate(source: .calendar, appName: "Calendar", bundleID: nil, title: "t", eventID: "e", eventEnd: t0 + 100))
    #expect(state.step(now: t0 + 99, inputs: [], events: [], url: { nil }).isEmpty)
    #expect(state.step(now: t0 + 100, inputs: [], events: [], url: { nil }) == [.ended(.eventEnded)])
}

@Test func meetingAddressesNeedTheRightHostAndPath() {
    for good in ["https://meet.google.com/x", "https://us02web.zoom.us/j/123", "https://teams.microsoft.com/l/meetup-join/1", "https://teams.cloud.microsoft/l/meetup-join/1", "https://company.webex.com/meet/me"] {
        #expect(MeetingLinks.isMeeting(URL(string: good)!), Comment(rawValue: good))
    }
    for bad in ["https://zoom.us/pricing", "https://notzoom.us/j/1", "https://example.com/meet.google.com", "https://slack.com/intl"] {
        #expect(!MeetingLinks.isMeeting(URL(string: bad)!), Comment(rawValue: bad))
    }
}

private final class Clock: Sendable {
    private let value = Mutex(t0)
    func now() -> Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

@Test func theDetectorFiresFromProcessesHoldingInputAndSkipsAnUnknownOne() async throws {
    let clock = Clock()
    let held = Mutex<[AudioProcess]>([])
    let detector = MeetingDetector(calendar: { [] }, focusedURL: { nil }, processes: { held.withLock { $0 } }, now: { clock.now() })
    detector.start()
    defer { detector.finish() }
    let mystery = AudioProcess(objectID: 1, pid: 10, bundleID: "", isRunningInput: true, isRunningOutput: false)
    let zoom = AudioProcess(objectID: 2, pid: 11, bundleID: "us.zoom.xos.helper", isRunningInput: true, isRunningOutput: true)
    held.withLock { $0 = [mystery, zoom] }
    let reader = Task { () -> MeetingSignal? in for await signal in detector.signals { return signal }; return nil }
    let timeout = Task {
        for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(500)); clock.advance(3) }
        reader.cancel()
    }
    let first = await reader.value
    timeout.cancel()
    guard case .started(let candidate)? = first else { Issue.record("no signal"); return }
    #expect(candidate.bundleID == "us.zoom.xos" && candidate.source == .callApp)
}
