import CloudKit
import Foundation
import Testing
@testable import RSync

struct NamingContractTests {
    private let slot = Date(timeIntervalSince1970: 1_800_000_000)

    private var names: [(SyncType, String)] {
        [(.segment, SyncName.segment("a1")), (.message, SyncName.message("m-1")),
         (.memoryItem, SyncName.memory("f1", kind: "fact")), (.memoryItem, SyncName.memory("l1", kind: "lesson")), (.memoryItem, SyncName.memory("profile", kind: "profile")),
         (.settings, SyncName.settings), (.routine, SyncName.routine("r1")), (.routineRun, SyncName.routineRun(routine: "r1", slot: slot)), (.goal, SyncName.goal("g1")),
         (.bookmark, SyncName.bookmark("b1")), (.historyEntry, SyncName.historyEntry("h1")), (.cookieSet, SyncName.cookieSet("c1")),
         (.presence, SyncName.presence(device: "d1")), (.macPreference, SyncName.macPreference(device: "d1")), (.lease, SyncName.lease(segment: "s1")),
         (.macTask, SyncName.task("t1")), (.macStep, SyncName.step(task: "t1", n: 3)),
         (.approvalPrompt, SyncName.approval("p1")), (.approvalDecision, SyncName.decision("p1")), (.notice, SyncName.notice("n1"))]
    }

    @Test func everyBuilderRoundTripsThroughItsRecordID() throws {
        for (type, name) in names {
            let key = try #require(SyncKey(recordID: SyncKey(type, name).recordID), "\(name)")
            #expect(key.type == type, "\(name)")
            #expect(key.name == name)
        }
    }

    @Test func everyTypeIsBuiltAndEveryPrefixBelongsToOneType() {
        #expect(Set(names.map(\.0)) == Set(SyncType.allCases))
        let prefixes = SyncName.table.map(\.prefix)
        #expect(Set(prefixes).count == prefixes.count)
        for (index, entry) in SyncName.table.enumerated() {
            for other in SyncName.table[(index + 1)...] { #expect(!other.prefix.hasPrefix(entry.prefix) || entry.exact, "\(other.prefix) hides behind \(entry.prefix)") }
        }
    }

    @Test func blobsAndUnknownNamesAreNotEngineRecords() {
        #expect(SyncKey(recordID: CKRecord.ID(recordName: SyncName.blob(file: "abc.png"))) == nil)
        #expect(SyncKey(recordID: CKRecord.ID(recordName: "nonsense")) == nil)
    }

    @Test func zonesMatchTheDesign() {
        let expected: [SyncType: SyncZone] = [
            .segment: .chat, .message: .chat, .memoryItem: .memory, .settings: .config, .routine: .config, .routineRun: .config, .goal: .config,
            .bookmark: .config, .historyEntry: .config, .cookieSet: .config,
            .presence: .work, .macPreference: .work, .lease: .work, .macTask: .work, .macStep: .work, .approvalPrompt: .work, .approvalDecision: .work, .notice: .work
        ]
        for type in SyncType.allCases { #expect(type.zone == expected[type], "\(type)") }
        #expect(SyncZone.allCases.map(\.id.zoneName) == ["rick-chat", "rick-memory", "rick-config", "rick-work"])
    }

    @Test func onlyTheLatencySensitiveTypesBypassTheDebounce() {
        #expect(Set(SyncType.allCases.filter(\.isPriority)) == [.lease, .macPreference, .approvalDecision, .macTask, .presence])
    }
}
