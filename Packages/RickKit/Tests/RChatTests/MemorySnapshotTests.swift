import Foundation
import Testing
@testable import RChat
@testable import RHome

struct MemorySnapshotTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func fact(_ id: String, _ text: String) -> MemoryFact { MemoryFact(id: id, text: text, source: "q", created: start, origin: "chat") }

    private func core(_ facts: [MemoryFact], about: String = "Name: Sam", limit: Int = 4_000, edited: Date? = nil) -> MemoryCore {
        MemoryCore(aboutYou: about, facts: facts, limit: limit, ownerEdited: edited)
    }

    @Test func theNoteHoldsTheProfileThenTheFactsAndIsEmptyWithNeither() throws {
        let note = MemorySnapshot.take(core([fact("a", "The user drinks tea.")]), now: start)
        #expect(note.text.hasSuffix("\n[profile] Name: Sam\n- The user drinks tea."))
        #expect(note.factIDs == ["a"] && note.takenAt == start)
        #expect(MemorySnapshot.take(core([], about: ""), now: start).text == "")
        #expect(try JSONDecoder().decode(MemorySnapshot.self, from: JSONEncoder().encode(note)) == note, "it is kept with the fold JSON")
    }

    @Test func theDeltaSaysWhatCameInWhatLeftAndWhatChanged() {
        let tea = fact("a", "The user drinks tea."), jazz = fact("b", "The user likes jazz.")
        let note = MemorySnapshot.take(core([tea, jazz]), now: start)
        #expect(note.delta(against: core([tea, jazz])) == nil)
        let added = note.delta(against: core([tea, jazz, fact("c", "The user runs on Sundays.")]))
        #expect(added?.contains("+ The user runs on Sundays.") == true && added?.contains("- The user") == false)
        let gone = note.delta(against: core([tea]))
        #expect(gone?.hasSuffix("- The user likes jazz.") == true && gone?.contains("\n+ ") == false)
        let changed = note.delta(against: core([fact("a", "The user drinks green tea."), jazz]))
        #expect(changed?.contains("+ The user drinks green tea.") == true && changed?.contains("- The user drinks tea.") == true)
    }

    @Test func theNoteIsTakenAgainOnAFoldANewLimitAProfileChangeAnOwnerEditOrALongDelta() {
        let tea = fact("a", "The user drinks tea.")
        let note = MemorySnapshot.take(core([tea]), now: start)
        #expect(!note.isStale(against: core([tea, fact("b", "The user likes jazz.")]), folds: 0), "a small change rides the delta")
        #expect(note.isStale(against: core([tea]), folds: 1))
        #expect(note.isStale(against: core([tea], limit: 2_000), folds: 0))
        #expect(note.isStale(against: core([tea], about: "Name: Samantha"), folds: 0))
        #expect(note.isStale(against: core([tea], edited: start.addingTimeInterval(1)), folds: 0))
        #expect(!note.isStale(against: core([tea], edited: start.addingTimeInterval(-1)), folds: 0))
        let many = (0..<40).map { fact("f\($0)", "The user keeps note \($0) about the long garden project.") }
        #expect(note.isStale(against: core([tea] + many), folds: 0))
    }
}
