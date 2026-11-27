import Foundation
import Testing
@testable import RChat
@testable import RTools

struct DateAndPagingTests {
    let cal = testCalendar()
    var parser: DateParser { DateParser(calendar: cal, now: testNow(cal)) }

    func span(_ text: String, _ parser: DateParser? = nil) throws -> String {
        let p = parser ?? self.parser
        let s = try p.parse(text)
        return s.hasTime ? p.calendar.compact(s.start) : "\(p.calendar.compact(s.start, time: false)) .. \(p.calendar.compact(s.end, time: false))"
    }

    @Test func dayWords() throws {
        #expect(try span("today") == "Wed 2026-10-28 .. Thu 2026-10-29")
        #expect(try span("Tomorrow") == "Thu 2026-10-29 .. Fri 2026-10-30")
        #expect(try span("yesterday") == "Tue 2026-10-27 .. Wed 2026-10-28")
        #expect(try span("this week") == "Sun 2026-10-25 .. Sun 2026-11-01")
        #expect(try span("next week") == "Sun 2026-11-01 .. Sun 2026-11-08")
        #expect(try span("next month") == "Sun 2026-11-01 .. Tue 2026-12-01")
        #expect(try span("next 3 days") == "Wed 2026-10-28 .. Sat 2026-10-31")
    }

    @Test func weekdaysResolveToTheUpcomingOne() throws {
        #expect(try span("friday") == "Fri 2026-10-30 .. Sat 2026-10-31")
        #expect(try span("this wednesday") == "Wed 2026-10-28 .. Thu 2026-10-29")
        #expect(try span("next wednesday") == "Wed 2026-11-04 .. Thu 2026-11-05")
        #expect(try span("mon") == "Mon 2026-11-02 .. Tue 2026-11-03")
    }

    @Test func timesOfDay() throws {
        #expect(try span("tomorrow 6pm") == "Thu 2026-10-29 18:00")
        #expect(try span("tomorrow at 6:30 pm") == "Thu 2026-10-29 18:30")
        #expect(try span("friday 18:05") == "Fri 2026-10-30 18:05")
        #expect(try span("today noon") == "Wed 2026-10-28 12:00")
        #expect(try span("6pm") == "Wed 2026-10-28 18:00")
        #expect(try span("9am") == "Thu 2026-10-29 09:00")
        #expect(try span("in 2 hours") == "Wed 2026-10-28 16:30")
        #expect(try span("tomorrow 12am") == "Thu 2026-10-29 00:00")
    }

    @Test func iso8601InTheUsersZone() throws {
        #expect(try span("2026-10-29T15:00") == "Thu 2026-10-29 15:00")
        #expect(try span("2026-10-29 15:00:30") == "Thu 2026-10-29 15:00")
        #expect(try span("2026-10-29T15:00:00Z") == "Thu 2026-10-29 08:00")
        #expect(try span("2026-10-29") == "Thu 2026-10-29 .. Fri 2026-10-30")
    }

    @Test func englishWordsAreResolvedBeforeTheSystemDetector() throws {
        #expect(try span("tomorrow") == "Thu 2026-10-29 .. Fri 2026-10-30")
    }

    @Test func aDateTheEnglishRulesMissAndTheSystemDetectorReadsIsAccepted() throws {
        let local = DateParser(calendar: Calendar.current, now: Date())
        let span = try local.parse("December 25, 2030")
        #expect(Calendar.current.component(.year, from: span.start) == 2030 && !span.hasTime)
    }

    @Test func rejectsGarbageWithAHint() {
        for text in ["soonish", "2026-13-40", "25:99", "tomorrow banana", ""] {
            #expect(throws: ChatError.self) { try parser.parse(text) }
        }
    }

    @Test func followsTheUsersTimeZoneAndDST() throws {
        let tokyo = testCalendar("Asia/Tokyo")
        let p = DateParser(calendar: tokyo, now: testNow(cal))
        #expect(try span("today", p) == "Thu 2026-10-29 .. Fri 2026-10-30")
        let day = try parser.parse("2026-11-01")
        #expect(day.end.timeIntervalSince(day.start) == 25 * 3600)
    }

    @Test func windowDefaultsToTodayAndExtendsToEnd() throws {
        let today = try parser.window(start: nil, end: nil)
        #expect(cal.compact(today.from, time: false) == "Wed 2026-10-28" && today.to.timeIntervalSince(today.from) == 86_400)
        let range = try parser.window(start: "tomorrow", end: "friday")
        #expect(cal.compact(range.from, time: false) == "Thu 2026-10-29" && cal.compact(range.to, time: false) == "Sat 2026-10-31")
        let moment = try parser.window(start: "tomorrow 9am", end: nil)
        #expect(moment.to.timeIntervalSince(moment.from) == 86_400)
        #expect(throws: ChatError.self) { try parser.window(start: "friday", end: "yesterday") }
    }

    @Test func linesPageWithAClearMoreAvailableHint() {
        let all = (1...100).map { "item \($0)" }
        let first = Page.lines(all, offset: nil)
        #expect(first.hasSuffix("[showing 1-40 of 100. More available: call again with offset=40]"))
        #expect(first.components(separatedBy: "\n").count == 41)
        let last = Page.lines(all, offset: 80)
        #expect(last.hasSuffix("item 100") && !last.contains("More available"))
        #expect(Page.lines(all, offset: 500).contains("No more results"))
        #expect(Page.lines([], offset: nil, empty: "Nothing.") == "Nothing.")
        #expect(Page.lines(["x" + String(repeating: "y", count: 1000)], offset: nil).count < 300)
    }

    @Test func linesStopAtTheCharacterLimitAndResumeWithoutGaps() {
        let all = (1...60).map { "event \($0) " + String(repeating: "x", count: 90) }
        var seen: [String] = [], offset: Int? = 0
        while let current = offset {
            let page = Page.lines(all, offset: current, limit: 700)
            #expect(page.count <= 700 + 80)
            let body = page.components(separatedBy: "\n").filter { $0.hasPrefix("event ") }
            #expect(!body.isEmpty && body.count < 40)
            seen += body
            offset = page.range(of: "offset=").flatMap { Int(page[$0.upperBound...].dropLast()) }
        }
        #expect(seen == all)
    }

    @Test func searchResultsShrinkTogetherInsteadOfDroppingTheLastOnes() {
        let results = (1...20).map { SearchResult(title: String(repeating: "t", count: 180), url: "https://example.com/\($0)", snippet: String(repeating: "s", count: 150)) }
        let roomy = WebSearch.format(results, provider: "x", page: 1)
        let tight = WebSearch.format(results, provider: "x", page: 1, characters: 1_600)
        #expect(roomy.count > 3_000 && tight.count <= 1_600)
        #expect(tight.contains("10. ") && tight.hasSuffix("[more: call again with page=2]"))
    }

    @Test func textPagesReassembleExactly() {
        let original = String((0..<15_500).map { index in "aé😀z".dropFirst(index % 4).first! })
        var rebuilt = "", offset: Int? = 0
        var pages = 0
        while let current = offset {
            let page = Page.text(original, offset: current)
            pages += 1
            if let hint = page.range(of: "\n[more available: ") {
                rebuilt += page[..<hint.lowerBound]
                offset = Int(page.components(separatedBy: "offset=").last!.dropLast())
            } else { rebuilt += page; offset = nil }
        }
        #expect(rebuilt == original && pages == 3)
        #expect(Page.text("", offset: nil) == "(empty)")
    }

    @Test func isoTimesOutOfRangeAreRejectedNotRolledOver() {
        for text in ["2026-10-29T25:00", "2026-10-29T10:60", "2026-10-29 10:00:75"] {
            #expect(throws: ChatError.self) { try parser.parse(text) }
        }
    }
}
