import Foundation
import Testing
@testable import RHome

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let today = MemoryStore.day(now)
private func old(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
private func fact(_ id: String, _ text: String = "x", origin: String = "chat", kind: MemoryKind = .fact, status: MemoryStatus = .tentative, confirmations: Int = 1, seen: Date? = nil, created: Date = now, on: String? = nil, until: String? = nil) -> MemoryFact {
    MemoryFact(id: id, text: text, source: "", created: created, origin: origin, kind: kind, status: status, on: on, until: until, seen: seen, confirmations: confirmations)
}
private func plan(_ facts: [MemoryFact]) -> [MemoryLint.Action] { MemoryLint.plan(facts, today: today, now: now) }

struct MemoryLintTests {
    @Test func anExpiredFactIsArchivedEvenWhenStated() {
        #expect(plan([fact("a", status: .confirmed, until: "2020-01-01"), fact("b", status: .confirmed, until: "2999-01-01")]) == [.archive(id: "a", reason: .expired, by: "lint")])
    }

    @Test func aTentativeChatFactNeverConfirmedGoesStaleAfterSixtyDays() {
        #expect(plan([fact("a", seen: old(61))]) == [.archive(id: "a", reason: .stale, by: "lint")])
        #expect(plan([fact("a", seen: old(59))]).isEmpty)
        #expect(plan([fact("a", confirmations: 2, seen: old(90))]).isEmpty)
        #expect(plan([fact("a", status: .learned, seen: old(90))]).isEmpty)
        #expect(plan([fact("a", created: old(90))]) == [.archive(id: "a", reason: .stale, by: "lint")], "no seen date falls back to created")
    }

    @Test func aPlanWithoutConfirmationGoesStaleByItsDateOrWhenItWasSeen() {
        #expect(plan([fact("a", kind: .plan, status: .learned, seen: old(70))]) == [.archive(id: "a", reason: .stale, by: "lint")])
        #expect(plan([fact("a", kind: .plan, status: .learned, seen: old(1), on: "2020-01-01")]) == [.archive(id: "a", reason: .stale, by: "lint")])
        #expect(plan([fact("a", kind: .plan, status: .learned, confirmations: 3, seen: old(70))]).isEmpty)
    }

    @Test func duplicatesKeepTheHigherStatusThenConfirmationsThenTheNewerAndMergeConfirmations() {
        let actions = plan([fact("a", "Likes tea.", status: .tentative, confirmations: 2), fact("b", "The user likes tea", status: .learned), fact("c", "likes TEA!", status: .learned, confirmations: 3, created: old(1))])
        #expect(actions == [.archive(id: "b", reason: .duplicate, by: "c"), .archive(id: "a", reason: .duplicate, by: "c"), .confirm(id: "c", confirmations: 6)])
        let sameStatus = plan([fact("a", "Likes tea.", created: old(2)), fact("b", "Likes tea.", created: old(1))])
        #expect(sameStatus == [.archive(id: "a", reason: .duplicate, by: "b"), .confirm(id: "b", confirmations: 2)])
        #expect(plan([fact("a", "Likes tea.", kind: .preference), fact("b", "Likes tea.", kind: .fact)]).isEmpty, "a different kind is a different fact")
    }

    @Test func handWrittenStatedAndOtherNamespacesAreLeftAlone() {
        let hand = fact("h", "Likes tea.", origin: "", status: .confirmed, seen: old(400), until: "2020-01-01")
        let stated = fact("s", "Likes tea.", status: .confirmed, seen: old(400))
        #expect(plan([hand, stated, fact("t", "Likes tea.", status: .learned)]) == [.archive(id: "t", reason: .duplicate, by: "s")], "a confirmed fact is never touched, and no confirmations are merged into it")
        #expect(plan([fact("a", "Likes tea.", origin: "agent:a", status: .learned), fact("b", "Likes tea.", origin: "agent:b", status: .learned)]).isEmpty)
        #expect(plan([hand]).isEmpty)
    }

    @Test func planningTwiceAfterApplyingChangesNothingAndHandlesThousands() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-lint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<5_000 {
            let body = index % 10 == 0 ? "Duplicate fact" : "Fact number \(index)"
            let extra = index % 7 == 0 ? "status: observed\nuntil: 2020-01-01\n" : ""
            try "---\ncreated: 2026-11-01T12:00:00Z\nsource: \"q\"\norigin: chat\n\(extra)---\n\(body)\n".write(to: folder.appendingPathComponent("f\(index).md"), atomically: true, encoding: .utf8)
        }
        let store = MemoryStore(directory: folder, embedder: nil)
        let started = ContinuousClock.now
        let first = await store.lint(now: Date())
        #expect(!first.isEmpty && ContinuousClock.now - started < .seconds(120))
        #expect(await store.lint(now: Date()).isEmpty, "idempotent")
        #expect(await store.archived().count > 0)
    }

    @Test func aFactEditedOutsideRickOrInSettingsIsNeverArchivedAsStaleOrADuplicate() {
        var edited = fact("e", seen: old(61)); edited.handEdited = true
        var settings = fact("s", seen: old(61)); settings.writer = MemoryWriter(path: .settings)
        #expect(plan([edited, settings]).isEmpty)
    }

    @Test func lessonsAgeOutWhenUnusedIdleOrUnhelpfulAndStayUnderTheCap() {
        let unused = fact("unused", created: old(46)), young = fact("young", created: old(10)), idle = fact("idle", created: old(200)), unhelpful = fact("unhelpful", created: old(5))
        let usage = ["unused": MemoryUsage(), "young": MemoryUsage(), "idle": MemoryUsage(injected: 4, lastInjected: old(91), misses: 0), "unhelpful": MemoryUsage(injected: 5, lastInjected: old(1), misses: 3)]
        #expect(MemoryLint.planLessons([unused, young, idle, unhelpful], usage: usage, now: now) == [
            .archive(id: "unused", reason: .stale, by: "lint"), .archive(id: "idle", reason: .stale, by: "lint"), .archive(id: "unhelpful", reason: .contradicted, by: "lint")])
        let legacy = fact("legacy", created: old(300))
        #expect(MemoryLint.planLessons([legacy], usage: [:], now: now).isEmpty, "a lesson counting never saw is not unused")
        #expect(MemoryLint.planLessons([legacy], usage: ["legacy": MemoryUsage(since: old(10))], now: now).isEmpty, "the clock starts when counting began")
        #expect(MemoryLint.planLessons([legacy], usage: ["legacy": MemoryUsage(since: old(46))], now: now) == [.archive(id: "legacy", reason: .stale, by: "lint")])
        #expect(MemoryLint.planLessons([fact("hand", origin: "", created: old(400))], usage: [:], now: now).isEmpty, "a hand-written lesson is never touched")
        let many = (0..<(MemoryLint.maxLessons + 2)).map { fact("l\($0)", created: old(Double($0) / 10)) }
        #expect(MemoryLint.planLessons(many, usage: [:], now: now) == [.archive(id: "l\(MemoryLint.maxLessons)", reason: .stale, by: "lint"), .archive(id: "l\(MemoryLint.maxLessons + 1)", reason: .stale, by: "lint")])
        #expect(MemoryLint.planLessons([], usage: [:], now: now).isEmpty)
    }

    @Test func zeroFactsPlanNothing() async {
        #expect(plan([]).isEmpty)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-lint-\(UUID().uuidString)")
        #expect(await MemoryStore(directory: folder, embedder: nil).lint().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
