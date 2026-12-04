import Foundation
import Testing
import os
@testable import RChat
@testable import RStore
@testable import RTools
@testable import RToolsCore

@MainActor
struct RoutineShellTests {
    private func file(_ steps: String, allow: String = "") throws -> RoutineFile {
        let text = "---\nname: Test\nschedule: every 1h\n\(allow)steps:\n\(steps)---\n"
        switch RoutineFile.parse(text, fileName: "test.md") {
        case .success(let file): return file
        case .failure(let failure): throw failure
        }
    }

    private func pin(_ file: RoutineFile, ceiling: Risk = .system) -> RoutineApproval {
        RoutineApproval(fileHash: file.approvalHash, commands: file.shellCommands, allow: file.allow, ceiling: ceiling, approvedAt: Date(), surface: "mac")
    }

    private func run(_ file: RoutineFile, pin: RoutineApproval? = nil, stdin: String? = nil, env: [String: String] = [:], _ h: Harness) async throws -> StepOutput {
        try await h.shellTool.routineRunner().run(file.steps[0], pin: pin ?? self.pin(file), file: file, stdin: stdin, env: env)
    }

    @Test func anApprovedCommandRunsExactlyAsWrittenInTheHomeFolder() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "ok\n") }
        let file = try file("  - id: one\n    run: ls ~/Desktop\n")
        let output = try await run(file, h)
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == "/bin/zsh" && spec.arguments == ["-lc", "ls ~/Desktop"] && spec.directory == h.home)
        #expect(output.ok && output.exit == 0 && output.text.contains("ok"))
    }

    @Test func aChangedFileVersionNeverRunsEvenWithTheSameCommand() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let approved = try file("  - id: one\n    run: ls\n")
        let edited = try file("  - id: one\n    run: ls\n  - id: two\n    run: pwd\n")
        await #expect(throws: ChatError.self) { _ = try await h.shellTool.routineRunner().run(edited.steps[0], pin: self.pin(approved), file: edited, stdin: nil, env: [:]) }
        #expect(h.process.specs.isEmpty)
    }

    @Test func aCommandRiskierThanTheApprovedCeilingDoesNotRun() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: touch notes.txt\n")
        await #expect(throws: ChatError.self) { _ = try await self.run(file, pin: self.pin(file, ceiling: .read), h) }
        #expect(h.process.specs.isEmpty)
    }

    @Test func aHardlineCommandIsNeverRunnableEvenWhenPinned() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: rm -rf /\n")
        await #expect(throws: ChatError.self) { _ = try await self.run(file, h) }
        #expect(h.process.specs.isEmpty)
    }

    @Test func aCommandThatAlwaysAsksCannotBePinned() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: echo hi > ~/.rick/routines/x.md\n")
        let vet = h.shellTool.routineRunner().vet("echo hi > ~/.rick/routines/x.md", cwd: nil)
        #expect(vet.alwaysAsk != nil)
        await #expect(throws: ChatError.self) { _ = try await self.run(file, h) }
        #expect(h.process.specs.isEmpty)
    }

    @Test func stdinIsAPrivateFileTheShellReadsAndTheCommandTextStaysStatic() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let contents = OSAllocatedUnfairLock<String?>(initialState: nil)
        h.process.reply { spec in
            if let path = spec.environment?["RICK_STEP_STDIN"] { contents.withLock { $0 = try? String(contentsOfFile: path, encoding: .utf8) } }
            return ProcessResult(output: "done")
        }
        let file = try file("  - id: one\n    run: wc -c\n")
        _ = try await run(file, stdin: "a'; rm -rf ~; echo '", h)
        let spec = try #require(h.process.specs.first)
        #expect(spec.arguments == ["-lc", "exec < \"$RICK_STEP_STDIN\"\nwc -c"])
        #expect(contents.withLock { $0 } == "a'; rm -rf ~; echo '")
        let path = try #require(spec.environment?["RICK_STEP_STDIN"])
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aStepCannotSetVariablesThatChangeWhichProgramRuns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: ls\n")
        for name in ["PATH", "HOME", "DYLD_INSERT_LIBRARIES", "ZDOTDIR", "PYTHONPATH", "NODE_OPTIONS", "GIT_SSH_COMMAND", "BAD-NAME", "1X"] {
            await #expect(throws: ChatError.self, "\(name)") { _ = try await self.run(file, env: [name: "x"], h) }
        }
        _ = try await run(file, env: ["REPORT_DATE": "today"], h)
        #expect(h.process.specs.count == 1 && h.process.specs[0].environment?["REPORT_DATE"] == "today")
    }

    @Test func aTimeoutOrNonzeroExitFailsTheStepAndSaysSo() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: ls\n")
        h.process.reply { _ in ProcessResult(status: 143, output: "partial", timedOut: true) }
        let slow = try await run(file, h)
        #expect(!slow.ok && slow.text.hasPrefix("Timed out"))
        h.process.reply { _ in ProcessResult(status: 2, output: "bad") }
        let failed = try await run(file, h)
        #expect(!failed.ok && failed.exit == 2)
    }

    @Test func parseJSONNeedsTheWholeOutputAndKeepsItsType() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let file = try file("  - id: one\n    run: ls\n    parse: json\n")
        h.process.reply { _ in ProcessResult(output: "{\"n\": 3}") }
        #expect(try await run(file, h).json?["n"] == .number(3))
        h.process.reply { _ in ProcessResult(output: "{\"n\": ", droppedBytes: 10) }
        let cut = try await run(file, h)
        #expect(!cut.ok && cut.json == nil)
    }

    @Test func aStepThatDrivesTheScreenOrRunsInAMissingFolderDoesNotRun() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let missing = try file("  - id: one\n    run: ls\n    cwd: ~/does-not-exist\n")
        await #expect(throws: ChatError.self) { _ = try await self.run(missing, h) }
        #expect(h.process.specs.isEmpty)
    }

    @Test func aShellWriteIntoTheRoutinesFolderOrHeartbeatAlwaysAsks() {
        let h = Harness()
        defer { h.cleanUp() }
        let runner = h.shellTool.routineRunner()
        for line in ["echo x > ~/.rick/HEARTBEAT.md", "cp a.md ~/.rick/routines/b.md", "rm ~/.rick/routines/b.md", "tee ~/.rick/routines/c.md < a.md"] {
            #expect(runner.vet(line, cwd: nil).alwaysAsk != nil, "\(line)")
        }
        #expect(runner.vet("cat ~/.rick/routines/b.md", cwd: nil).alwaysAsk == nil)
    }
}
