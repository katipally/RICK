import Foundation
import RChat
import RStore
import Testing
@testable import REngine

private func parse(_ front: String, body: String = "", every: String = "1h") throws -> RoutineFile {
    switch RoutineFile.parse("---\nname: Gate\nschedule: every \(every)\n\(front)---\n\(body)", fileName: "gate.md") {
    case .success(let file): return file
    case .failure(let failure): throw failure
    }
}

private func approval(for file: RoutineFile) -> RoutineApproval {
    RoutineApproval(fileHash: file.approvalHash, commands: file.shellCommands, allow: file.allow, ceiling: .system, approvedAt: Date(), surface: "mac")
}

private let shellSteps = "steps:\n  - id: one\n    run: ls ~/Desktop\n"

struct RoutineGateTests {
    @Test func aPlainPromptRoutineNeedsNoApproval() throws {
        let file = try parse("", body: "Read my calendar.")
        #expect(RoutineGate.standing(of: file, approval: nil) == .notNeeded)
    }

    @Test func shellStepsAndAllowListsAreNewUntilApprovedForExactlyThisVersion() throws {
        let file = try parse(shellSteps)
        #expect(RoutineGate.standing(of: file, approval: nil) == .pending)
        #expect(RoutineGate.standing(of: file, approval: approval(for: file)) == .approved)
        let allowOnly = try parse("allow: [files.write]\n", body: "Save a note.")
        #expect(RoutineGate.standing(of: allowOnly, approval: nil) == .pending)
        #expect(RoutineGate.standing(of: allowOnly, approval: approval(for: allowOnly)) == .approved)
    }

    @Test func editingTheBodyScheduleNameOrNotifyKeepsTheApprovalButAStepOrAllowEditAsksAgain() throws {
        let file = try parse(shellSteps, body: "Old words.")
        let pin = approval(for: file)
        let reworded = try parse(shellSteps, body: "New words.", every: "2h")
        let renamed = try parse("notify: silent\n" + shellSteps, body: "Old words.")
        #expect(RoutineGate.standing(of: reworded, approval: pin) == .approved && RoutineGate.standing(of: renamed, approval: pin) == .approved)
        let otherCommand = try parse(shellSteps.replacingOccurrences(of: "ls ~/Desktop", with: "ls ~/Documents"))
        let widened = try parse("allow: [files.write]\n" + shellSteps)
        #expect(RoutineGate.standing(of: otherCommand, approval: pin) == .pending && RoutineGate.standing(of: widened, approval: pin) == .pending)
    }

    @Test func anApprovalNeverCarriesOverFromACommandListThatChanged() throws {
        let file = try parse(shellSteps)
        var stale = approval(for: file)
        stale.commands = ["rm -rf ~"]
        #expect(RoutineGate.standing(of: file, approval: stale) == .pending)
    }

    @Test func theCardNamesEveryCommandItsFolderAndTheAllowList() throws {
        let file = try parse("allow: [files.write]\nsteps:\n  - id: one\n    run: ls ~/Desktop\n    cwd: ~/Documents\n  - id: two\n    run: pwd\n")
        let review = RoutineGate.review(file, name: "Gate", path: "routines/gate.md", runner: nil)
        #expect(review.approvable)
        #expect(review.card.contains("1. ls ~/Desktop") && review.card.contains("Folder: ~/Documents") && review.card.contains("2. pwd"))
        #expect(review.card.contains("files.write") && review.card.contains("routines/gate.md") && review.card.contains(String(file.approvalHash.prefix(8))))
    }

    @Test func aRoutineWithNothingToApproveHasNoCard() throws {
        let file = try parse(shellSteps)
        #expect(RoutineGate.review(file, name: "Gate", path: "routines/gate.md", runner: nil).approvable == false)
    }
}
