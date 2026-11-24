import Foundation
import Testing
@testable import RHome

/// The world the engine reads, as plain variables a test sets.
@MainActor
private final class World {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var settings = ProactiveSettings()
    var meeting = false, fullscreen = false, notchOpen = false, typing = false, focus = false, pillVisible = true
    var fullscreenReads = 0
    var notified: [String] = []
    var retracted: [String] = []
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func center(home: RickHome? = nil) -> ProactiveCenter {
        var environment = ProactiveEnvironment()
        environment.now = { [unowned self] in now }
        environment.calendar = calendar
        environment.inMeeting = { [unowned self] in meeting }
        environment.fullscreen = { [unowned self] in fullscreenReads += 1; return fullscreen }
        environment.notchOpen = { [unowned self] in notchOpen }
        environment.typing = { [unowned self] in typing }
        environment.focus = { [unowned self] in focus }
        environment.pillVisible = { [unowned self] in pillVisible }
        let center = ProactiveCenter(home: home, settings: { [unowned self] in settings }, environment: environment)
        center.onNotify = { [unowned self] in notified.append($0.id) }
        center.onRetract = { [unowned self] in retracted.append($0) }
        return center
    }

    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    /// Past the boot hold.
    func settle() { advance(ProactivePolicy.bootHold + 1) }
}

private func tempHome() -> RickHome {
    RickHome(root: FileManager.default.temporaryDirectory.appendingPathComponent("rick-proactive-\(UUID().uuidString)", isDirectory: true))
}

private func suggestion(_ id: String = "s1", kind: Suggestion.Kind = .promise, urgency: Suggestion.Urgency = .normal, confidence: Double = 0.95, audience: Suggestion.Audience = .needsYou,
                        expires: Date? = nil, pattern: String? = nil) -> Suggestion {
    Suggestion(id: id, kind: kind, urgency: urgency, confidence: confidence, title: "Title \(id)", detail: "Detail", expires: expires, audience: audience,
               actions: [.init(id: "yes", label: "Yes", role: .primary), .init(id: "later", label: "Later", role: .secondary), .init(id: "skip", label: "Skip", role: .dismiss)], pattern: pattern)
}

@MainActor @Test func onlyASuggestionThatPassedThePolicyIsReportedShown() {
    let world = World()
    let center = world.center()
    var shown: [String] = []
    center.onShown = { shown.append($0.id) }
    center.submit(suggestion("due", kind: .reminder, urgency: .urgent))
    world.meeting = true
    center.submit(suggestion("later", kind: .followUp, urgency: .normal))
    #expect(shown == ["due"], "a meeting holds back the second one, so it is never read out")
}

// MARK: - Urgent bypass

@MainActor @Test func anUrgentItemBreaksThroughBootHoldVolumeBudgetAndThreshold() {
    let world = World()
    world.settings.volume = .off
    let center = world.center()
    let decision = center.submit(suggestion("due", kind: .reminder, urgency: .urgent, confidence: 0.1))
    #expect(decision == .init(outcome: .pillAndNotification, reason: .urgent))
    #expect(center.current?.id == "due" && world.notified == ["due"])
}

@MainActor @Test func urgentItemsAreNotCountedAgainstTheBudget() {
    let world = World()
    world.settings.volume = .low
    let center = world.center()
    world.settle()
    for n in 0..<6 { center.submit(suggestion("u\(n)", kind: .reminder, urgency: .urgent)); world.advance(1) }
    world.advance(1_000)
    #expect(center.submit(suggestion("n1", kind: .promise)).outcome == .pill)
}

// MARK: - Budget, threshold, cooldown

@MainActor @Test func theDailyBudgetScalesWithVolume() {
    for (volume, budget) in [(ProactiveVolume.off, 0), (.low, 2), (.normal, 5), (.high, 10)] {
        let world = World()
        world.settings.volume = volume
        let center = world.center()
        world.settle()
        var shown = 0
        for n in 0..<14 {
            if center.submit(suggestion("\(volume)\(n)", kind: .other, confidence: 1)).outcome == .pill { shown += 1 }
            world.advance(4_000)
        }
        #expect(shown == budget, "\(volume)")
        #expect(ProactivePolicy.dailyBudget(volume) == budget)
    }
}

@MainActor @Test func theBudgetStartsAgainTomorrow() {
    let world = World()
    world.settings.volume = .low
    let center = world.center()
    world.settle()
    for n in 0..<2 { center.submit(suggestion("a\(n)", kind: .other, confidence: 1)); world.advance(7_200) }
    #expect(center.submit(suggestion("a2", kind: .other, confidence: 1)).outcome == .briefOnly)
    world.advance(24 * 3_600)
    #expect(center.submit(suggestion("a3", kind: .other, confidence: 1)).outcome == .pill)
}

@MainActor @Test func theConfidenceThresholdFollowsVolumeAndBelowItGoesToTheBrief() {
    for (volume, confidence, expected) in [(ProactiveVolume.low, 0.8, ProactiveDecision.Outcome.briefOnly), (.low, 0.9, .pill),
                                           (.normal, 0.6, .briefOnly), (.normal, 0.75, .pill), (.high, 0.5, .briefOnly), (.high, 0.6, .pill)] {
        let world = World()
        world.settings.volume = volume
        let center = world.center()
        world.settle()
        #expect(center.submit(suggestion(confidence: confidence)).outcome == expected, "\(volume) \(confidence)")
    }
}

@MainActor @Test func theThresholdClimbsAsTheBudgetFills() {
    let world = World()
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a", kind: .other, confidence: 0.72)).outcome == .pill)
    world.advance(7_200)
    for n in 0..<3 { center.submit(suggestion("f\(n)", kind: .other, confidence: 1)); world.advance(7_200) }
    #expect(center.submit(suggestion("b", kind: .other, confidence: 0.72)).outcome == .briefOnly)
}

@MainActor @Test func aKindCoolsDownAndAnyTwoPillsKeepAGap() {
    let world = World()
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("p1", kind: .promise)).outcome == .pill)
    world.advance(60)
    #expect(center.submit(suggestion("r1", kind: .reminder)) == .briefOnly(.cooldown), "within the global gap")
    world.advance(300)
    #expect(center.submit(suggestion("p2", kind: .promise)) == .briefOnly(.cooldown), "same kind inside its cooldown")
    #expect(center.submit(suggestion("r2", kind: .reminder)).outcome == .pill, "another kind past the gap")
    world.advance(1_800)
    #expect(center.submit(suggestion("p3", kind: .promise)).outcome == .pill, "after the cooldown")
}

@MainActor @Test func dismissingAKindSeveralTimesDoublesItsCooldown() {
    #expect(ProactivePolicy.kindCooldown(.reminder, spacing: 1, streak: 2) == 600)
    #expect(ProactivePolicy.kindCooldown(.reminder, spacing: 1, streak: 3) == 1_200)
    #expect(ProactivePolicy.kindCooldown(.reminder, spacing: 1, streak: 5) == 4_800)
    #expect(ProactivePolicy.kindCooldown(.reminder, spacing: 1, streak: 40) == ProactivePolicy.longestCooldown)
    #expect(ProactivePolicy.kindCooldown(.meeting, spacing: 1, streak: 9) == 0)
    let world = World()
    let center = world.center()
    world.settle()
    for n in 0..<3 {
        center.submit(suggestion("r\(n)", kind: .reminder))
        center.notNow(id: "r\(n)")
        world.advance(700)
    }
    #expect(center.submit(suggestion("r3", kind: .reminder)) == .briefOnly(.cooldown), "700 s is past 600 but not the backed-off 1200")
    world.advance(600)
    #expect(center.submit(suggestion("r4", kind: .reminder)).outcome == .pill)
}

@MainActor @Test func anAcceptedSuggestionEndsTheBackoff() async {
    let world = World()
    let center = world.center()
    world.settle()
    for n in 0..<3 { center.submit(suggestion("r\(n)", kind: .reminder)); center.notNow(id: "r\(n)"); world.advance(700) }
    world.advance(600)
    center.submit(suggestion("ok", kind: .reminder))
    await center.perform("yes", on: "ok")
    world.advance(700)
    #expect(center.submit(suggestion("next", kind: .reminder)).outcome == .pill)
}

// MARK: - Dedupe

@MainActor @Test func theSameIdIsShownOnceAndRefreshedInPlaceWhileItWaits() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    var again = suggestion("a")
    again.title = "Fresher"
    #expect(center.submit(again) == .silent(.duplicate))
    #expect(center.current?.title == "Fresher" && center.queue.isEmpty)
}

@MainActor @Test func anAnsweredIdStaysQuietForADayEvenIfItsProducerKeepsSubmitting() async {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a", kind: .promise))
    await center.perform("yes", on: "a")
    world.advance(7_200)
    #expect(center.submit(suggestion("a", kind: .promise)) == .silent(.duplicate))
    world.advance(24 * 3_600)
    #expect(center.submit(suggestion("a", kind: .promise)).outcome == .pill)
}

@MainActor @Test func theDeliveredLedgerSurvivesARelaunch() {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let world = World()
    world.center(home: home).submit(suggestion("b", urgency: .urgent))
    world.advance(300)
    let second = world.center(home: home)
    #expect(second.submit(suggestion("b", urgency: .urgent)) == .silent(.duplicate))
}

// MARK: - Declined set

@MainActor @Test func neverForThisBlocksTheIdAndItsPatternAcrossARelaunch() {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let world = World()
    let first = world.center(home: home)
    world.settle()
    first.submit(suggestion("p-alex-1", pattern: "promise:alex"))
    first.neverForThis(id: "p-alex-1")
    #expect(first.current == nil)
    let second = world.center(home: home)
    world.settle()
    world.advance(3_600)
    #expect(second.submit(suggestion("p-alex-1")) == .silent(.declined))
    #expect(second.submit(suggestion("p-alex-2", pattern: "promise:alex")) == .silent(.declined))
    #expect(second.submit(suggestion("p-sam-1", pattern: "promise:sam")).outcome == .pill)
    #expect(second.neverCount == 2)
    second.forgetBlocks()
    #expect(second.neverCount == 0)
    #expect(world.center(home: home).neverCount == 0, "the reset is saved too")
}

@MainActor @Test func notNowSnoozesAndTheItemReturnsAfterwards() {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let world = World()
    let center = world.center(home: home)
    world.settle()
    center.submit(suggestion("a"))
    center.notNow(id: "a")
    #expect(center.current == nil)
    #expect(center.submit(suggestion("a")) == .silent(.duplicate), "it is already waiting")
    world.advance(3_600)
    center.tick()
    #expect(center.current == nil, "still snoozed")
    #expect(world.center(home: home).submit(suggestion("a")) == .deferred(.snoozed), "the snooze is saved")
    world.advance(4 * 3_600)
    center.tick()
    #expect(center.current?.id == "a")
}

// MARK: - Boot hold, suppression, quiet hours

@MainActor @Test func nothingNonUrgentShowsDuringTheBootHold() {
    let world = World()
    let center = world.center()
    world.advance(ProactivePolicy.bootHold - 1)
    #expect(center.submit(suggestion("a")) == .briefOnly(.boot))
    world.advance(2)
    #expect(center.submit(suggestion("b")).outcome == .pill)
}

@MainActor @Test func eachSuppressionKeepsNonUrgentOutOfTheWayAndMakesUrgentWait() {
    let cases: [(ProactiveDecision.Reason, (World) -> Void, (World) -> Void)] = [
        (.meeting, { $0.meeting = true }, { $0.meeting = false }),
        (.fullscreen, { $0.fullscreen = true }, { $0.fullscreen = false }),
        (.notchOpen, { $0.notchOpen = true }, { $0.notchOpen = false }),
        (.typing, { $0.typing = true }, { $0.typing = false }),
        (.focus, { $0.focus = true }, { $0.focus = false })
    ]
    for (reason, begin, end) in cases {
        let world = World()
        let center = world.center()
        world.settle()
        begin(world)
        #expect(center.submit(suggestion("n")) == .briefOnly(reason), "\(reason)")
        #expect(center.submit(suggestion("u", kind: .reminder, urgency: .urgent)) == .deferred(reason), "\(reason)")
        center.tick()
        #expect(center.current == nil && world.notified.isEmpty, "\(reason) shows nothing")
        end(world)
        center.tick()
        #expect(center.current?.id == "u" && world.notified == ["u"], "\(reason) lets the urgent one through at the next allowed moment")
        #expect(center.briefQueue.map(\.id) == ["n"])
    }
}

@MainActor @Test func anIdleTickReadsNoBlockers() {
    let world = World()
    let center = world.center()
    world.settle()
    for _ in 0..<3 { center.tick(); world.advance(15) }
    #expect(world.fullscreenReads == 0)
}

@MainActor @Test func aTickReadsBlockersOnlyWhileASuggestionIsShownOrHeld() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    let submitted = world.fullscreenReads
    center.tick()
    #expect(world.fullscreenReads == submitted + 1)
    world.fullscreen = true
    center.tick()
    #expect(center.current == nil && world.fullscreenReads == submitted + 2)
    center.tick()
    #expect(world.fullscreenReads == submitted + 3)
    world.fullscreen = false
    center.tick()
    #expect(center.current?.id == "a")
}

@MainActor @Test func aFocusIsIgnoredWhenTheSettingIsOff() {
    let world = World()
    world.settings.respectFocus = false
    world.focus = true
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a")).outcome == .pill)
}

@MainActor @Test func aPillAlreadyUpIsParkedWhenAMeetingStartsAndReturnsWhenItEnds() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    world.meeting = true
    center.tick()
    #expect(center.current == nil && center.more == 0)
    world.advance(600)
    center.tick()
    #expect(center.current == nil)
    world.meeting = false
    center.tick()
    #expect(center.current?.id == "a")
}

@MainActor @Test func anOpenNotchDoesNotTakeBackAPillTheUserIsLookingAt() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    world.notchOpen = true
    center.tick()
    #expect(center.current?.id == "a")
}

@MainActor @Test func quietHoursSendNonUrgentToTheBriefAndLetUrgentThrough() {
    let world = World()
    world.settings.quietHours = true
    world.settings.quietStartMinute = 7 * 60 + 30
    world.settings.quietEndMinute = 9 * 60
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a")) == .briefOnly(.quiet))
    #expect(center.submit(suggestion("u", kind: .reminder, urgency: .urgent)).outcome == .pillAndNotification)
}

@MainActor @Test func quietHoursMayWrapPastMidnight() {
    var settings = ProactiveSettings()
    settings.quietHours = true
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
    #expect(settings.isQuiet(at: midnight.addingTimeInterval(23 * 3_600), calendar: calendar))
    #expect(settings.isQuiet(at: midnight.addingTimeInterval(3 * 3_600), calendar: calendar))
    #expect(!settings.isQuiet(at: midnight.addingTimeInterval(12 * 3_600), calendar: calendar))
    settings.quietEndMinute = settings.quietStartMinute
    #expect(!settings.isQuiet(at: midnight.addingTimeInterval(23 * 3_600), calendar: calendar))
}

// MARK: - Brief queue

@MainActor @Test func lowValueItemsWaitForTheBriefBestFirstAndQuietDaysShowNothing() {
    let world = World()
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("fyi", audience: .fyi)) == .briefOnly(.fyi))
    #expect(center.submit(suggestion("meh", confidence: 0.55)) == .briefOnly(.lowConfidence))
    #expect(center.submit(suggestion("fine", confidence: 0.6)) == .briefOnly(.lowConfidence))
    #expect(center.submit(suggestion("noise", confidence: 0.2)) == .silent(.lowConfidence))
    #expect(center.submit(suggestion("low", urgency: .low, confidence: 0.6)) == .briefOnly(.lowConfidence))
    #expect(center.submit(suggestion("lowest", urgency: .low, confidence: 0.5)) == .silent(.lowConfidence))
    #expect(center.current == nil && center.queue.isEmpty)
    #expect(center.takeBriefQueue().map(\.id) == ["fyi", "fine", "meh", "low"])
    #expect(center.briefQueue.isEmpty)
}

@MainActor @Test func sideChatAndRoutineOffersFollowTheirOwnSwitches() {
    let world = World()
    world.settings.sideChats = false
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("s", kind: .sideChat)) == .silent(.source))
    #expect(center.submit(suggestion("r", kind: .routine)).outcome == .pill)
    world.settings.routines = false
    #expect(center.submit(suggestion("r2", kind: .routine)) == .silent(.source))
}

@MainActor @Test func theHeldQueueIsBoundedAndLapsesAfterADay() {
    let world = World()
    world.settings.volume = .off
    let center = world.center()
    world.settle()
    for n in 0..<(ProactiveCenter.briefLimit + 3) { center.submit(suggestion("q\(n)", confidence: 0.9)) }
    #expect(center.briefQueue.count == ProactiveCenter.briefLimit)
    world.advance(ProactiveCenter.briefTTL + 1)
    center.tick()
    #expect(center.briefQueue.isEmpty)
}

@MainActor @Test func aSourceSwitchedOffIsSilent() {
    let world = World()
    world.settings.promises = false
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a", kind: .promise)) == .silent(.source))
    #expect(center.submit(suggestion("b", kind: .reminder)).outcome == .pill)
}

@MainActor @Test func anUnansweredPillGoesToTheBriefAfterAWhile() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    world.advance(ProactiveCenter.displayTTL + 1)
    center.tick()
    #expect(center.current == nil && center.briefQueue.map(\.id) == ["a"])
}

// MARK: - Expiry

@MainActor @Test func expiredSuggestionsAreDroppedWhereverTheyWait() {
    let world = World()
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("old", expires: world.now.addingTimeInterval(-1))) == .silent(.expired))
    center.submit(suggestion("shown", expires: world.now.addingTimeInterval(60)))
    center.submit(suggestion("brief", confidence: 0.6, expires: world.now.addingTimeInterval(60)))
    world.meeting = true
    center.submit(suggestion("held", kind: .reminder, urgency: .urgent, expires: world.now.addingTimeInterval(60)))
    #expect(center.current?.id == "shown" && center.briefQueue.count == 1)
    world.advance(61)
    center.tick()
    #expect(center.current == nil && center.briefQueue.isEmpty && center.held.isEmpty)
    world.meeting = false
    center.tick()
    #expect(center.current == nil, "the urgent one expired while it waited, so it never shows")
}

// MARK: - Master switch, Stop Everything, queue

@MainActor @Test func theMasterSwitchSilencesEverythingAndClearsWhatWaits() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    center.submit(suggestion("b", confidence: 0.6))
    world.settings.enabled = false
    center.tick()
    #expect(center.current == nil && center.briefQueue.isEmpty)
    #expect(center.submit(suggestion("c", kind: .reminder, urgency: .urgent)) == .silent(.off))
    #expect(world.retracted.contains("a"))
}

@MainActor @Test func clearPendingRemovesPillsAndWaitersButKeepsTheBriefRemindersAndBlocksNothing() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    center.submit(suggestion("b", confidence: 0.6))
    world.meeting = true
    center.submit(suggestion("u", kind: .reminder, urgency: .urgent))
    center.clearPending()
    #expect(center.current == nil && center.queue.isEmpty && center.held.map(\.suggestion.id) == ["u"] && !center.isExpanded, "a reminder the person set is not cleared")
    #expect(center.briefQueue.map(\.id) == ["b"])
    world.meeting = false
    #expect(center.submit(suggestion("z", kind: .reminder, urgency: .urgent)).outcome == .pillAndNotification, "nothing was declined")
}

@MainActor @Test func aReminderSurvivesStopEverythingAndTheMasterSwitchAndIsNotifiedWhenItExpiresUnseen() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    center.submit(suggestion("r", kind: .reminder, urgency: .urgent, expires: world.now.addingTimeInterval(600)))
    center.clearPending()
    #expect(center.current?.id == "r" && world.retracted.contains("a"))
    world.settings.enabled = false
    center.tick()
    #expect(center.current?.id == "r", "the master switch does not take a reminder away")
    world.advance(601)
    center.tick()
    #expect(center.current == nil && world.notified.filter { $0 == "r" }.count == 2, "an unseen reminder becomes a notification instead of vanishing")
}

@MainActor @Test func pillsShowOneAtATimeWithTheRestQueuedAndUrgentGoesFirst() async {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a", kind: .promise))
    world.advance(400)
    center.submit(suggestion("b", kind: .reminder))
    #expect(center.current?.id == "a" && center.queue.map(\.id) == ["b"] && center.more == 1)
    world.advance(400)
    center.submit(suggestion("u", kind: .followUp, urgency: .urgent))
    #expect(center.current?.id == "u" && center.queue.map(\.id) == ["a", "b"])
    await center.perform("later", on: "u")
    #expect(center.current?.id == "a" && center.more == 1)
    center.expand()
    #expect(center.isExpanded)
    await center.perform("later", on: "a")
    #expect(center.current?.id == "b" && !center.isExpanded, "a new card starts compact")
}

@MainActor @Test func theNotificationFallbackFollowsPillVisibility() {
    let world = World()
    world.pillVisible = false
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a")) == .pill(notify: true))
    #expect(world.notified == ["a"])
}

// MARK: - Actions

@MainActor @Test func anActionRunsTheProducersHandlerAndEndsTheSuggestionUnlessItKeepsTheCardOpen() async {
    let world = World()
    let center = world.center()
    world.settle()
    var heard: [String] = []
    var card = suggestion("a")
    card.card = SuggestionCard(sections: [.init(id: "s", rows: [.init(id: "r", title: "Row", actions: [.init(id: "open", label: "Open", keepsOpen: true)])])])
    center.submit(card) { heard.append($0) }
    await center.perform("open", on: "a")
    #expect(heard == ["open"] && center.current?.id == "a")
    await center.perform("nope", on: "a")
    #expect(heard == ["open"], "an action the suggestion never offered does nothing")
    await center.perform("yes", on: "a")
    #expect(heard == ["open", "yes"] && center.current == nil && world.retracted.contains("a"))
}

@MainActor @Test func withdrawingTakesASuggestionDownFromEveryPlace() {
    let world = World()
    let center = world.center()
    world.settle()
    center.submit(suggestion("a"))
    center.submit(suggestion("b", confidence: 0.6))
    center.withdraw(id: "a")
    center.withdraw(id: "b")
    #expect(center.current == nil && center.briefQueue.isEmpty)
}

// MARK: - History log

@MainActor @Test func theLogRecordsDecisionsAndAnswersWithOnlyATitleAndStaysCapped() async {
    let home = tempHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let world = World()
    let center = world.center(home: home)
    world.settle()
    var long = suggestion("a")
    long.title = String(repeating: "x", count: 300)
    long.detail = "SECRET SCREEN TEXT"
    center.submit(long)
    await center.perform("yes", on: "a")
    let entries = center.history
    #expect(entries.map(\.decision) == ["pill", nil] && entries.last?.response == "accepted:yes")
    #expect(entries.allSatisfy { $0.title.count <= ProactiveLog.titleLimit })
    let file = try? String(contentsOf: home.proactive.appendingPathComponent("history.jsonl"), encoding: .utf8)
    #expect(file?.contains("SECRET") == false)
    #expect(world.center(home: home).history.count == 2, "it survives a relaunch")

    let log = ProactiveLog(url: home.proactive.appendingPathComponent("cap.jsonl"), cap: 8)
    for n in 0..<40 { log.record(suggestion("\(n)"), at: world.now, decision: "silent") }
    #expect(log.entries.count <= 10 && log.entries.last?.suggestion == "39")
    #expect(ProactiveLog(url: home.proactive.appendingPathComponent("cap.jsonl"), cap: 8).entries.last?.suggestion == "39")
    let lines = (try? String(contentsOf: home.proactive.appendingPathComponent("cap.jsonl"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    #expect(lines <= 10)
}

// MARK: - Settings

@Test func proactiveSettingsDefaultOnAndRoundTripAsSnakeCase() throws {
    let defaults = try RickSettings.decode(Data("{}".utf8)).proactive
    #expect(defaults.enabled && defaults.volume == .normal && defaults.sideChats && defaults.routines && !defaults.quietHours)
    var chosen = RickSettings()
    chosen.proactive.volume = .low
    chosen.proactive.followUps = false
    chosen.proactive.quietStartMinute = 450
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"follow_ups\" : false") && text.contains("\"quiet_start_minute\" : 450") && text.contains("\"volume\" : \"low\""))
    #expect(try RickSettings.decode(data) == chosen)
    let loose = try RickSettings.decode(Data(#"{"proactive": {"volume": "loud", "quiet_start_minute": 99999, "enabled": false}}"#.utf8)).proactive
    #expect(loose.volume == .normal && loose.quietStartMinute == 1_439 && !loose.enabled && loose.reminders)
    let retired = try RickSettings.decode(Data(#"{"proactive": {"stuck_helper": false, "brief": false, "morning_brief_minute": 450, "reminders": false}}"#.utf8))
    let encoded = String(decoding: try retired.encoded(), as: UTF8.self)
    #expect(!retired.proactive.reminders && !encoded.contains("stuck_helper") && !encoded.contains("brief"))
}

// MARK: - Attention

@MainActor @Test func attentionSuggestionsFollowTheirSwitchAndTheThirtyMinuteCooldown() {
    let world = World()
    let center = world.center()
    world.settle()
    #expect(center.submit(suggestion("a1", kind: .attention)).outcome == .pill)
    world.advance(600)
    #expect(center.submit(suggestion("a2", kind: .attention)) == .briefOnly(.cooldown))
    world.advance(1_800)
    #expect(center.submit(suggestion("a3", kind: .attention)).outcome == .pill)
    world.settings.attention = false
    #expect(center.submit(suggestion("a4", kind: .attention)) == .silent(.source))
}

@Test func attentionIsOnByDefaultAndOldSettingsFilesStillDecode() throws {
    #expect(ProactiveSettings().attention)
    let old = try JSONDecoder().decode(ProactiveSettings.self, from: Data(#"{"routines": false}"#.utf8))
    #expect(old.attention && !old.routines)
}
