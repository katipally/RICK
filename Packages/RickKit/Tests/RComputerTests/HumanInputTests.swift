import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

// MARK: Motion

private func samples(_ plan: MotionPlan) -> [[Double]] { plan.samples.map { [$0.t, Double($0.point.x), Double($0.point.y)] } }

@Test func aMotionPlanIsTheSameForTheSameSeedAndDifferentForAnother() {
    let a = HumanMotion.plan(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 600, y: 340), targetWidth: 30, seed: 7)
    let b = HumanMotion.plan(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 600, y: 340), targetWidth: 30, seed: 7)
    let c = HumanMotion.plan(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 600, y: 340), targetWidth: 30, seed: 8)
    #expect(samples(a) == samples(b) && a.duration == b.duration && a.arrival == b.arrival)
    #expect(samples(a) != samples(c))
}

@Test func aMotionPlanStartsAtFromAndEndsExactlyOnTheAimAtItsArrival() {
    let routes: [(CGPoint, CGPoint)] = [(.zero, CGPoint(x: 700, y: -260)), (CGPoint(x: 5, y: 5), CGPoint(x: 9, y: 7)), (CGPoint(x: 900, y: 900), CGPoint(x: 200, y: 250)),
                                        (CGPoint(x: -300, y: 40), CGPoint(x: 2400, y: 1300))]
    for seed in UInt64(0)..<60 {
        for (from, to) in routes {
            let plan = HumanMotion.plan(from: from, to: to, seed: seed)
            #expect(plan.samples.first?.point == from && plan.samples.last?.point == to && plan.start == from && plan.end == to)
            #expect(plan.arrival == plan.samples.last?.t && plan.arrival >= plan.duration)
            #expect(plan.arrival - plan.duration <= 0.25, "a correction is short")
        }
    }
}

@Test func theFittsTimeIsClampedAndGrowsWithDistanceAndShrinksWithTheTarget() {
    func mean(_ distance: CGFloat, _ width: CGFloat) -> Double {
        let durations = (0..<80).map { HumanMotion.plan(from: .zero, to: CGPoint(x: distance, y: 0), targetWidth: width, seed: $0).duration }
        #expect(durations.allSatisfy { HumanMotion.durationRange.contains($0) })
        return durations.reduce(0, +) / 80
    }
    #expect(HumanMotion.durationRange == 0.15...0.7)
    #expect(mean(30, 24) < mean(200, 24) && mean(200, 24) < mean(2500, 24) + 0.0001)
    #expect(mean(100, 100) < mean(100, 6))
    #expect(abs(mean(8000, 4) - 0.7) < 1e-9, "even the farthest, smallest target stays snappy")
}

@Test func theSamplesRunAbout120HzInOrderAndNeverTeleport() {
    for seed in UInt64(0)..<40 {
        let plan = HumanMotion.plan(from: .zero, to: CGPoint(x: 800, y: 300), seed: seed)
        let times = plan.samples.map(\.t)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 > $0 && $1 - $0 <= 1 / HumanMotion.sampleRate + 0.0006 })
        let biggest = zip(plan.samples, plan.samples.dropFirst()).map { hypot($1.point.x - $0.point.x, $1.point.y - $0.point.y) }.max() ?? 0
        #expect(biggest < 40, "seed \(seed): \(biggest) points in one step")
    }
}

@Test func theBendStaysUnderTwelvePercentAndProgressMostlyMovesTowardTheAim() {
    let to = CGPoint(x: 500, y: 0)
    for seed in UInt64(0)..<120 {
        let plan = HumanMotion.plan(from: .zero, to: to, targetWidth: 20, seed: seed)
        #expect(plan.samples.allSatisfy { abs($0.point.y) <= 0.12 * 500 + 4 })
        let remaining = plan.samples.map { hypot(to.x - $0.point.x, to.y - $0.point.y) }
        #expect(zip(remaining, remaining.dropFirst()).allSatisfy { $1 - $0 < 4 }, "seed \(seed) jumped backwards")
        let backwards = zip(remaining, remaining.dropFirst()).filter { $1 > $0 }.count
        #expect(Double(backwards) < 0.3 * Double(remaining.count), "seed \(seed) wandered")
    }
}

@Test func theAimIsOnlyOvershotOnLongMovesAndNeverWhenAskedNotTo() {
    var overshot = 0
    for seed in UInt64(0)..<200 {
        let long = HumanMotion.plan(from: .zero, to: CGPoint(x: 600, y: 0), seed: seed)
        let past = long.samples.map { $0.point.x }.max() ?? 0
        if past > 601.5 { overshot += 1; #expect(past <= 600 + HumanMotion.maxOvershoot + 2) }
        #expect(HumanMotion.plan(from: .zero, to: CGPoint(x: 40, y: 0), seed: seed).samples.allSatisfy { $0.point.x <= 40 + 3 })
        #expect(HumanMotion.plan(from: .zero, to: CGPoint(x: 600, y: 0), seed: seed, overshoot: false).samples.allSatisfy { $0.point.x <= 600 + 3 })
    }
    #expect(overshot > 10 && overshot < 100, "about one long move in five overshoots: \(overshot)")
}

@Test func theLandingScattersAroundTheAimAndSettlesInsideTheTarget() {
    for seed in UInt64(0)..<80 {
        let to = CGPoint(x: 400, y: 100)
        let plan = HumanMotion.plan(from: .zero, to: to, targetWidth: 16, seed: seed, overshoot: false)
        let late = plan.samples.filter { $0.t >= plan.arrival * 0.9 }
        #expect(late.allSatisfy { hypot($0.point.x - to.x, $0.point.y - to.y) < 16 / 2 + 6 })
    }
}

@Test func aPlanIsReadAtAnyTimeByInterpolationAndCanBeStretched() throws {
    let plan = HumanMotion.plan(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 300, y: 200), seed: 3, overshoot: false)
    #expect(plan.point(at: -1) == plan.start && plan.point(at: plan.arrival + 5) == plan.end)
    let middle = plan.samples[plan.samples.count / 2]
    #expect(plan.point(at: middle.t) == middle.point)
    let (a, b) = (plan.samples[4], plan.samples[5])
    let between = plan.point(at: (a.t + b.t) / 2)
    #expect(abs(between.x - (a.point.x + b.point.x) / 2) < 0.001 && abs(between.y - (a.point.y + b.point.y) / 2) < 0.001)
    let slow = plan.retimed(to: 2)
    #expect(slow.arrival == 2 && slow.start == plan.start && slow.end == plan.end && slow.samples.count == plan.samples.count)
    let still = HumanMotion.plan(from: CGPoint(x: 5, y: 5), to: CGPoint(x: 5.2, y: 5), seed: 1)
    #expect(still.samples.count == 1 && still.duration == 0 && still.arrival == 0 && still.point(at: 3) == CGPoint(x: 5.2, y: 5))
}

@Test func theSpeedProfileStartsFastAndLandsSlowly() {
    var last = 0.0
    for step in 0...200 {
        let progress = HumanMotion.progress(Double(step) / 200, mu: -0.9, sigma: 0.36)
        #expect(progress >= last && (0...1).contains(progress))
        last = progress
    }
    #expect(HumanMotion.progress(1, mu: -0.9, sigma: 0.36) == 1 && HumanMotion.progress(0, mu: -0.9, sigma: 0.36) == 0)
    let early = HumanMotion.progress(0.5, mu: -0.9, sigma: 0.36)
    #expect(early > 0.6, "more than half the way in half the time: the second half is the slow landing")
}

// MARK: Click timing

@Test func clickTimingStaysInItsRangesAndTwoClicksStayInsideTheDoubleClickInterval() {
    var reactions: [Double] = [], holds: [Double] = []
    for seed in UInt64(0)..<600 {
        for interval in [0.5, 0.3] {
            let timing = ClickTiming.make(count: 2, seed: seed, doubleClickInterval: interval)
            let (reaction, hold, gap) = (timing.reaction.seconds, timing.holds.map(\.seconds), timing.gaps[0].seconds)
            #expect((0.04 - 1e-9...0.2 + 1e-9).contains(reaction) && hold.allSatisfy { (0.05 - 1e-9...0.16 + 1e-9).contains($0) } && gap >= 0.06 - 1e-9)
            #expect(hold[0] + gap < interval, "down to down must be inside \(interval)")
            if interval == 0.5 { reactions.append(reaction); holds += hold }
        }
    }
    #expect(abs(reactions.reduce(0, +) / Double(reactions.count) - 0.08) < 0.006)
    #expect(abs(holds.reduce(0, +) / Double(holds.count) - 0.09) < 0.005)
    #expect(ClickTiming.make(count: 1, seed: 1, doubleClickInterval: 0.5).gaps.isEmpty)
    #expect(ClickTiming.make(count: 2, seed: 9, doubleClickInterval: 0.5) == ClickTiming.make(count: 2, seed: 9, doubleClickInterval: 0.5))
}

@Test func aShortDoubleClickIntervalShrinksTheHoldAndTheGapSoTwoClicksStayOneDoubleClick() {
    for interval in [0.2, 0.1, 0.05] {
        for seed in UInt64(0)..<300 {
            let timing = ClickTiming.make(count: 2, seed: seed, doubleClickInterval: interval)
            #expect(timing.holds[0].seconds + timing.gaps[0].seconds <= interval * 0.8 + 1e-9, "down to down stays under 80% of \(interval)")
        }
    }
    #expect(ClickTiming.make(count: 2, seed: 3, doubleClickInterval: 0).gaps[0] >= .zero)
}

@Test func aRealClickPlanHoldsEachPressForItsTimeAndNumbersTheClicks() {
    let timing = ClickTiming.make(count: 2, seed: 4, doubleClickInterval: 0.5)
    let steps = PointerPlans.realClick(at: CGPoint(x: 3, y: 4), count: 9, timing: ClickTiming.make(count: 2, seed: 4, doubleClickInterval: 0.5))
    #expect(steps.map(\.kind) == [.down, .up, .down, .up] && steps.map(\.clickState) == [1, 1, 2, 2])
    #expect(steps[0].delayAfter == timing.holds[0] && steps[1].delayAfter == timing.gaps[0] && steps[2].delayAfter == timing.holds[1] && steps[3].delayAfter == .zero)
    #expect(PointerPlans.realClick(at: .zero, count: 1, timing: ClickTiming.make(count: 1, seed: 4, doubleClickInterval: 0.5)).map(\.kind) == [.down, .up])
}

@Test func dragTimingStaysShort() {
    for seed in UInt64(0)..<300 {
        let timing = DragTiming.make(seed: seed)
        #expect((0.06 - 1e-9...0.22 + 1e-9).contains(timing.preHold.seconds) && (0.04 - 1e-9...0.14 + 1e-9).contains(timing.settle.seconds))
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) * 1e-18 }
}

// MARK: Keymap

@Test func aUSKeymapTypesCapitalsWithShiftAndSymbolsWithTheirOwnKeys() {
    let map = USLayout.keymap
    #expect(map.stroke(for: "a") == KeyStroke(code: 0))
    #expect(map.stroke(for: "A") == KeyStroke(code: 0, shift: true))
    #expect(map.stroke(for: "@") == KeyStroke(code: 19, shift: true) && map.stroke(for: "2") == KeyStroke(code: 19))
    #expect(map.stroke(for: "1") == KeyStroke(code: 18) && map.stroke(for: " ") == KeyStroke(code: 49) && map.stroke(for: "?") == KeyStroke(code: 44, shift: true))
    #expect(map.stroke(for: "\n") == nil && map.stroke(for: "é") == nil)
    #expect(map.count > 90)
}

@Test func theKeymapPrefersFewerModifiersTheMainBlockAndTheLowestKey() {
    let map = KeyboardKeymap { code, shift, option in
        switch (code, shift, option) {
        case (0, false, false): "q"
        case (0, true, false): "Q"
        case (5, false, false): "q"
        case (7, true, false): "q"
        case (82, false, false): "0"
        case (29, false, false): "0"
        case (9, false, true): "@"
        case (9, true, true): "@"
        case (11, false, false): "\r"
        case (12, false, false): "\u{1B}"
        default: nil
        }
    }
    #expect(map.stroke(for: "q") == KeyStroke(code: 0), "no modifier beats shift, and the lowest code wins")
    #expect(map.stroke(for: "0") == KeyStroke(code: 29), "the number pad is skipped")
    #expect(map.stroke(for: "@") == KeyStroke(code: 9, option: true))
    #expect(map.stroke(for: "\r") == nil && map.stroke(for: "\u{1B}") == nil)
}

@Test func chordsFollowTheLayoutForLettersAndSymbolsAndKeepFixedCodesForNamedKeys() throws {
    let dvorakLike = KeyboardKeymap { code, shift, option in
        guard !option else { return nil }
        let swapped: [CGKeyCode: String] = [0: "a", 1: "o", 37: "n", 38: "h", 18: "&", 49: " "]
        guard let typed = swapped[code] else { return nil }
        return shift ? (code == 18 ? "1" : typed.uppercased()) : typed
    }
    #expect(try ComputerKeys.chord(key: "o", modifiers: ["cmd"], layout: dvorakLike).code == 1)
    #expect(try ComputerKeys.chord(key: "O", modifiers: [], layout: dvorakLike).code == 1)
    let one = try ComputerKeys.chord(key: "1", modifiers: ["cmd"], layout: dvorakLike)
    #expect(one.code == 18 && !one.flags.contains(.maskShift) && one.flags.contains(.maskCommand), "a Command digit follows the number row, not the layout's Shift")
    let typed = try ComputerKeys.chord(key: "1", modifiers: [], layout: dvorakLike)
    #expect(typed.code == 18 && typed.flags.contains(.maskShift), "a plain digit still types the character the layout types")
    let us = USLayout.keymap
    #expect(try ComputerKeys.chord(key: "l", modifiers: ["cmd"], layout: us).code == 37)
    let plus = try ComputerKeys.chord(key: "plus", modifiers: ["cmd"], layout: us)
    #expect(plus.code == 24 && plus.flags.contains(.maskShift) && plus.modifiers.count == 2)
    #expect(try ComputerKeys.chord(key: "return", modifiers: [], layout: dvorakLike).code == 36)
    #expect(try ComputerKeys.chord(key: "F5", modifiers: [], layout: dvorakLike).code == 96)
    #expect(try ComputerKeys.chord(key: "space", modifiers: [], layout: dvorakLike).code == 49)
    #expect(try ComputerKeys.chord(key: "l", modifiers: ["cmd"], layout: dvorakLike).code == 37, "a character the layout lacks falls back to the fixed US code")
    #expect(try ComputerKeys.chord(keys: ["cmd", "o"], layout: dvorakLike).code == 1)
    #expect(throws: ComputerKeyError.self) { try ComputerKeys.chord(key: "nonsense", modifiers: [], layout: us) }
}

@Test func shortcutsOnAnAzertyLikeLayoutKeepTheNumberRowAndUnshiftedLetters() throws {
    let azerty = KeyboardKeymap { code, shift, option in
        guard !option else { return nil }
        let rows: [CGKeyCode: (plain: String, shifted: String)] = [18: ("&", "1"), 19: ("é", "2"), 20: ("\"", "3"), 12: ("a", "A"), 0: ("q", "Q"), 41: ("m", "M"), 43: (";", ".")]
        return rows[code].map { shift ? $0.shifted : $0.plain }
    }
    for (name, code) in [("1", 18), ("2", 19), ("3", 20)] as [(String, CGKeyCode)] {
        let chord = try ComputerKeys.chord(key: name, modifiers: ["cmd"], layout: azerty)
        #expect(chord.code == code && chord.flags == .maskCommand && chord.modifiers.count == 1, "cmd+\(name)")
    }
    let control = try ComputerKeys.chord(key: "1", modifiers: ["ctrl", "shift"], layout: azerty)
    #expect(control.code == 18 && control.flags == [.maskControl, .maskShift], "Shift is held only because the chord names it")
    let letter = try ComputerKeys.chord(key: "a", modifiers: ["cmd"], layout: azerty)
    #expect(letter.code == 12 && letter.flags == .maskCommand, "a letter uses its unshifted key")
    #expect(try ComputerKeys.chord(key: "q", modifiers: ["cmd"], layout: azerty).code == 0)
}

@Test func typedKeysUseTheLayoutThenAPayloadAndRealKeysForReturnAndTab() {
    let a = TypedKey.resolve("A", keymap: USLayout.keymap)
    #expect(a == TypedKey(character: "A", code: 0, shift: true, option: false, text: nil))
    let accent = TypedKey.resolve("é", keymap: USLayout.keymap)
    #expect(accent.code == 0 && accent.text == "é" && !accent.shift && !accent.isLetter)
    #expect(TypedKey.resolve("\n", keymap: USLayout.keymap).code == 36 && TypedKey.resolve("\r\n", keymap: nil).code == 36 && TypedKey.resolve("\t", keymap: nil).code == 48)
    #expect(TypedKey.resolve("a", keymap: nil).text == "a", "per-process delivery sends text")
}

@Test func theSystemLayoutBuildsAKeymapWithoutPostingAnything() async throws {
    let map = await SystemKeyboardLayouts().keymap(ascii: true)
    if let map { #expect(map.count > 20) }
}

// MARK: Rhythm

private let prose = """
The quick brown fox jumps over the lazy dog, and then it sat down to think about what it had done. "Was it worth it?" it asked. Nobody answered; the \
forest was quiet. In the morning, the farmer found 12 eggs, 3 carrots and a note that read: see you at 5pm. He shrugged, put the kettle on, and \
started to write his reply: Thanks for the visit, we will leave the gate open next time. Then he went back to bed and slept until noon.
"""

private func keys(_ text: String) -> [TypedKey] { text.map { TypedKey.resolve($0, keymap: USLayout.keymap) } }

@Test func typingRunsAboutOneHundredFiftyWordsAMinuteWithTyposOff() {
    let text = String(repeating: prose + " ", count: 6)
    var rates: [Double] = []
    for seed in UInt64(1)...6 {
        let events = HumanTyping.plan(keys(text), seed: seed)
        let seconds = events.last?.at ?? 1
        rates.append(Double(text.count) / 5 / (seconds / 60))
        #expect(!events.contains { $0.code == HumanTyping.backspace }, "typos are off by default")
    }
    let mean = rates.reduce(0, +) / Double(rates.count)
    #expect((127.5...172.5).contains(mean), "\(mean) words a minute")
    #expect(HumanTyping.typoRate == 0)
}

@Test func typingIsTheSameForTheSameSeedAndEstimatedWithHeadroom() {
    let a = HumanTyping.plan(keys(prose), seed: 5), b = HumanTyping.plan(keys(prose), seed: 5), c = HumanTyping.plan(keys(prose), seed: 6)
    #expect(a == b && a != c)
    #expect(HumanTyping.estimate(characters: 1000) > (a.last?.at ?? 0) * Double(1000) / Double(prose.count), "the budget estimate is never optimistic")
}

@Test func everyKeyIsHeldBrieflyAndNeverPressedAgainBeforeItsRelease() {
    for seed in UInt64(1)...8 {
        let events = HumanTyping.plan(keys(String(repeating: "Hello, WORLD! llll eeee 1234 aaa ", count: 20)), seed: seed)
        var downAt: [CGKeyCode: Double] = [:]
        for event in events {
            if event.down {
                #expect(downAt[event.code] == nil, "key \(event.code) pressed twice")
                downAt[event.code] = event.at
            } else if let start = downAt.removeValue(forKey: event.code), !event.isModifier {
                #expect((0.03 - 1e-9...0.12 + 1e-9).contains(event.at - start), "hold \(event.at - start)")
            }
        }
        #expect(downAt.isEmpty, "everything pressed is released")
        #expect(zip(events, events.dropFirst()).allSatisfy { $0.at <= $1.at })
    }
}

@Test func rolloverHappensOnlyBetweenLettersOfDifferentKeys() {
    let text = String(repeating: "the rain in Spain, 4 or 5 of them: x-ray. ", count: 40)
    let typed = keys(text)
    var rollovers = 0
    for seed in UInt64(1)...6 {
        var held: [CGKeyCode: Int] = [:]
        for event in HumanTyping.plan(typed, seed: seed) where !event.isModifier {
            if event.down {
                for (_, other) in held {
                    rollovers += 1
                    #expect(typed[event.index].character.isLetter && typed[other].character.isLetter && typed[other].code != event.code)
                }
                held[event.code] = event.index
            } else { held[event.code] = nil }
        }
    }
    #expect(rollovers > 20, "rollover does happen: \(rollovers)")
}

@Test func shiftIsPressedAsAKeyHeldAcrossCapitalsAndReleasedBeforeALowerCase() {
    func shifts(_ text: String) -> (events: [KeyEvent], downs: [KeyEvent], ups: [KeyEvent]) {
        let events = HumanTyping.plan(keys(text), seed: 3)
        let modifiers = events.filter(\.isModifier)
        return (events, modifiers.filter(\.down), modifiers.filter { !$0.down })
    }
    let caps = shifts("HELLO")
    #expect(caps.downs.count == 1 && caps.ups.count == 1 && caps.downs[0].code == KeyboardKeymap.shiftCode)
    let first = caps.events.first { !$0.isModifier }, last = caps.events.last { !$0.isModifier }
    #expect(caps.downs[0].at < (first?.at ?? 0) && caps.ups[0].at > (last?.at ?? 0))
    #expect(caps.events.filter { !$0.isModifier }.allSatisfy { $0.flags.contains(.maskShift) })
    let mixed = shifts("Hi")
    let i = mixed.events.first { $0.index == 1 && !$0.isModifier && $0.down }
    #expect(mixed.downs.count == 1 && mixed.ups.count == 1 && mixed.ups[0].at < (i?.at ?? 0) && i?.flags.contains(.maskShift) == false)
    let all = shifts("a!b?C")
    #expect(all.downs.count == 2 && all.ups.count == 2, "! and b, ? and C: Shift stays down across ? and C")
    #expect(all.events.allSatisfy { $0.flags.subtracting([.maskShift, .maskAlternate]).isEmpty })
}

@Test func optionIsHeldForACharacterThatNeedsItAndAPayloadNeedsNoModifier() {
    let map = KeyboardKeymap { code, shift, option in code == 9 && option && !shift ? "@" : code == 0 && !shift && !option ? "a" : nil }
    let events = HumanTyping.plan(["a@a".map { TypedKey.resolve($0, keymap: map) }].flatMap { $0 }, seed: 2)
    let options = events.filter { $0.isModifier }
    #expect(options.count == 2 && options.allSatisfy { $0.code == KeyboardKeymap.optionCode })
    #expect(events.first { $0.code == 9 && $0.down }?.flags == .maskAlternate)
    let payload = HumanTyping.plan(["é", "A"].map { TypedKey.resolve($0, keymap: nil) }, seed: 2)
    #expect(payload.allSatisfy { !$0.isModifier && $0.flags.isEmpty } && payload.compactMap(\.text).count == payload.count)
}

@Test func digitsAndSymbolsAreSlowerAndPausesFollowSpacesAndPunctuation() {
    func perKey(_ text: String) -> Double {
        let runs = (UInt64(1)...6).map { seed in (HumanTyping.plan(keys(text), seed: seed).last?.at ?? 0) / Double(text.count) }
        return runs.reduce(0, +) / Double(runs.count)
    }
    #expect(perKey(String(repeating: "1234567890", count: 30)) > perKey(String(repeating: "qwertyuiop", count: 30)) * 1.1)
    #expect(perKey(String(repeating: "ab. ", count: 60)) > perKey(String(repeating: "abc ", count: 60)) * 1.3, "sentence ends take longer")
    #expect(perKey(String(repeating: "ab\n", count: 60)) > perKey(String(repeating: "abc", count: 60)) * 1.3, "so do new lines")
    #expect(perKey(String(repeating: "th", count: 200)) < perKey(String(repeating: "qz", count: 200)), "common pairs are quicker")
}

@Test func typosWhenSwitchedOnSlipToANeighbourAndAreBackspacedAwayLeavingTheTextIntact() {
    let text = String(repeating: "quick brown fox jumps over ", count: 12)
    let typed = keys(text)
    let events = HumanTyping.plan(typed, seed: 9, typoRate: 0.3)
    #expect(events.contains { $0.code == HumanTyping.backspace })
    var output: [Character] = []
    var shift = false
    for event in events {
        if event.isModifier { shift = event.flags.contains(.maskShift); continue }
        guard event.down else { continue }
        if event.code == HumanTyping.backspace { _ = output.popLast() } else if let character = USLayout.character(event.code, shift: shift) { output.append(character) }
    }
    #expect(String(output) == text)
}
