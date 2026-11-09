import Foundation
import RHome
import Testing
@testable import RMeetings

private func line(_ channel: MeetingChannel, _ start: Int, _ text: String) -> MeetingLine {
    MeetingLine(channel: channel, startMS: start, endMS: start + 1_000, text: text)
}

@Test func aMeLineThatRepeatsATHEMLineInTheEchoWindowIsDropped() {
    let them = [line(.them, 10_000, "Let us move the launch to Thursday morning")]
    let me = [line(.me, 10_900, "let us move the launch to thursday morning"), line(.me, 30_000, "let us move the launch to thursday morning")]
    let merged = MeetingTranscriber.merge(me: me, them: them)
    #expect(merged.map(\.startMS) == [10_000, 30_000] && merged.map(\.channel) == [.them, .me])
}

@Test func shortAcknowledgementsAndNearbyDifferentSpeechAreKept() {
    let them = [line(.them, 5_000, "okay sure"), line(.them, 6_000, "we ship on Friday for sure")]
    let me = [line(.me, 5_200, "okay sure"), line(.me, 6_300, "I will write the notes now")]
    #expect(MeetingTranscriber.merge(me: me, them: them).count == 4)
}

@Test func theMergeIsOrderedByTimeWhateverTheInputOrder() {
    let merged = MeetingTranscriber.merge(me: [line(.me, 9_000, "b"), line(.me, 1_000, "a")], them: [line(.them, 5_000, "c")])
    #expect(merged.map(\.startMS) == [1_000, 5_000, 9_000])
}

@Test func theSummarizerSeesOneTimestampedLinePerUtterance() {
    let text = MeetingTranscriber.text(of: [line(.me, 65_000, "hello"), line(.them, 125_000, "hi")])
    let rows = text.split(separator: "\n")
    #expect(rows.count == 2 && rows[0].hasPrefix("[1:05] ") && rows[1].hasPrefix("[2:05] "))
}
