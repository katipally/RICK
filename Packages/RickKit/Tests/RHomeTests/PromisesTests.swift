import Foundation
import Testing
@testable import RHome

private let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()
private let now = try! Date("2026-11-04T14:00:00Z", strategy: .iso8601)
private let friday = try! Date("2026-11-06T10:00:00Z", strategy: .iso8601)

private func candidate(_ what: String = "Send the deck to Sam", quote: String = "I'll send the deck to Sam by Friday", due: Date = friday, source: PromiseCandidate.Source = .screen, confidence: Double = 0.8) -> PromiseCandidate {
    PromiseCandidate(what: what, quote: quote, due: due, source: source, confidence: confidence)
}

@Suite struct PromisesTests {
    @Test func theSameCommitmentFromTwoSourcesIsOneWhateverTheWording() {
        let found = [candidate(source: .chat), candidate("send deck to Sam by Friday", source: .screen), candidate("Send the SAM deck!", source: .meeting)]
        let kept = Promises.unique(found, now: now, calendar: utcCalendar)
        #expect(kept.count == 1 && kept[0].source == .chat, "the first source to offer it wins")
    }

    @Test func theSameWordsOnAnotherDayOrADifferentTaskAreKept() {
        let monday = try! Date("2026-11-09T10:00:00Z", strategy: .iso8601)
        let found = [candidate(), candidate(due: monday), candidate("Book flights for the offsite")]
        #expect(Promises.unique(found, now: now, calendar: utcCalendar).count == 3)
    }

    @Test func aCandidateWithoutAQuoteAWordOrAFutureTimeIsNeverOffered() {
        #expect(Promises.unique([candidate(quote: "  ")], now: now, calendar: utcCalendar).isEmpty, "ungrounded")
        #expect(Promises.unique([candidate("")], now: now, calendar: utcCalendar).isEmpty)
        #expect(Promises.unique([candidate(due: now)], now: now, calendar: utcCalendar).isEmpty, "not ahead")
        #expect(Promises.unique([candidate(confidence: 0.59)], now: now, calendar: utcCalendar).isEmpty)
        #expect(Promises.unique([candidate(confidence: 0.6)], now: now, calendar: utcCalendar).count == 1)
    }

    @Test func aQuoteMustReallyBeInTheText() {
        let text = "Thanks!  I'll send the Deck to Sam\nby Friday, promise."
        #expect(Promises.contains("i’ll send the deck to sam by friday", in: text), "case, spacing, line breaks and the style of apostrophe do not matter")
        #expect(Promises.contains("I'll send the deck to Sam by Friday", in: text))
        #expect(Promises.contains("send the report", in: text) == false)
        #expect(Promises.contains("", in: text) == false)
    }

    @Test func theIdIsStableAcrossWordingAndOrderButNotAcrossDays() {
        let monday = try! Date("2026-11-09T10:00:00Z", strategy: .iso8601)
        #expect(Promises.id(candidate("Send the deck to Sam"), calendar: utcCalendar) == Promises.id(candidate("sam: send deck!"), calendar: utcCalendar))
        #expect(Promises.id(candidate(), calendar: utcCalendar) != Promises.id(candidate(due: monday), calendar: utcCalendar))
    }

    @Test func urgencyAndExpiryFollowTheDueTime() {
        #expect(Promises.urgency(due: now.addingTimeInterval(3_600), now: now) == .urgent)
        #expect(Promises.urgency(due: now.addingTimeInterval(7_200), now: now) == .urgent)
        #expect(Promises.urgency(due: now.addingTimeInterval(7_201), now: now) == .normal)
        let soon = now.addingTimeInterval(3_600)
        #expect(Promises.expiry(due: soon, now: now) == soon.addingTimeInterval(-300))
        let imminent = now.addingTimeInterval(60)
        #expect(Promises.expiry(due: imminent, now: now) == now.addingTimeInterval(30), "never later than half the wait")
        #expect(Promises.expiry(due: now.addingTimeInterval(5 * 86_400), now: now) == now.addingTimeInterval(86_400), "a far due time does not keep a pill for days")
    }
}

@Suite struct FollowUpReplyTests {
    @Test func theLastDraftLineAndWhatFollowsItAreTheDraft() {
        let reply = "Sam has not replied yet.\n\nDraft: Hi Sam, any news on the deck?\nThanks!"
        #expect(FollowUpReply.parse(reply) == .init(statement: "Sam has not replied yet.", draft: "Hi Sam, any news on the deck?\nThanks!"))
    }

    @Test func markdownAroundTheMarkerAndQuotesAroundTheDraftAreIgnored() {
        #expect(FollowUpReply.parse("Nothing yet.\n**Draft:** \"Hi Sam, checking in.\"") == .init(statement: "Nothing yet.", draft: "Hi Sam, checking in."))
        #expect(FollowUpReply.parse("draft: ping") == .init(statement: nil, draft: "ping"))
    }

    @Test func noDraftOrAnEmptyOneIsNothingToOffer() {
        #expect(FollowUpReply.parse("Sam replied this morning.") == nil)
        #expect(FollowUpReply.parse("Sam replied.\nDraft:   ") == nil)
        #expect(FollowUpReply.parse("") == nil)
    }

    @Test func aLongDraftIsCut() {
        #expect(FollowUpReply.parse("x\nDraft: " + String(repeating: "a", count: 5_000))?.draft.count == FollowUpReply.draftLimit)
    }

    @Test func waitingOnSomeoneIsRecognised() {
        for text in ["waiting for Sam's reply", "Still waiting on legal", "no response from the vendor yet", "Sam hasn't replied", "awaiting approval", "need to follow up with Priya"] {
            #expect(FollowUpReply.isWaiting(text), "\(text)")
        }
        for text in ["Meeting at 3pm", "I replied to Sam", "waited in line"] { #expect(!FollowUpReply.isWaiting(text), "\(text)") }
    }
}
