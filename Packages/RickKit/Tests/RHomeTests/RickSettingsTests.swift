import Foundation
import Testing
@testable import RHome

@Test func retiredKeysAreDroppedOnTheNextWriteWhileHandAddedOnesStay() throws {
    let old = try RickSettings.decode(Data(#"{"wake_word": true, "telegram_enabled": true, "meetings_enabled": true, "dictation": {"enabled": false}, "my_own_key": 1}"#.utf8))
    let text = String(decoding: try old.encoded(), as: UTF8.self)
    for key in ["wake_word", "telegram_enabled", "meetings_enabled", "dictation"] { #expect(!text.contains("\"\(key)\""), "\(key)") }
    #expect(text.contains("\"my_own_key\" : 1"))
}

@Test func newKeysStartAtTheirDefaults() {
    let settings = RickSettings()
    #expect(settings.backgroundModel == "" && settings.spendMonthlyCap == 0 && !settings.safariConnector && settings.proactive.watching)
    let phone = settings.phone
    #expect(phone.canView && phone.canControl && phone.canApprove)
    #expect(phone.sendQuestions && phone.sendApprovals && phone.sendSuggestions && phone.sendSummaries)
    #expect(phone.suggestionsPerDay == 3 && phone.awayWhenLocked && phone.awayIdleMinutes == 10)
}

@Test func thePhoneObjectRoundTripsAsSnakeCaseAndClampsItsNumbers() throws {
    var chosen = RickSettings()
    chosen.phone.canControl = false
    chosen.phone.suggestionsPerDay = 7
    chosen.phone.awayIdleMinutes = 0
    let data = try chosen.encoded()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"can_control\" : false") && text.contains("\"suggestions_per_day\" : 7") && text.contains("\"away_idle_minutes\" : 0"))
    #expect(try RickSettings.decode(data) == chosen)
    let loose = try RickSettings.decode(Data(#"{"phone": {"suggestions_per_day": 999, "away_idle_minutes": -5, "can_view": "yes"}, "spend_monthly_cap": -3}"#.utf8))
    #expect(loose.phone.suggestionsPerDay == 20 && loose.phone.awayIdleMinutes == 0 && loose.phone.canView && loose.spendMonthlyCap == 0)
}
