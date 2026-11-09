import Darwin
import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct ShellToolTests {
    @Test func alwaysAsksShowingTheExactCommandAndFolder() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "a.txt\nb.txt\n") }
        let result = try await h.shellTool.call(arguments: .init(command: "ls ~/Desktop | head -5"))
        #expect(result == "exit 0\na.txt\nb.txt\n")
        let request = try #require(h.presenter.asked.first)
        #expect(request.key == "shell.run#system" && request.risk == .system && request.summary.hasSuffix("\nls ~/Desktop | head -5") && request.summary.contains(h.home.path))
        #expect(request.headline == "Run in \(h.home.path). Risk: Only reads and prints." && request.detail == "ls ~/Desktop | head -5")
        let spec = try #require(h.process.specs.first)
        #expect(spec.executable == "/bin/zsh" && spec.arguments == ["-lc", "ls ~/Desktop | head -5"] && spec.directory == h.home && spec.timeout == .seconds(30))
    }

    @Test func theCardNamesTheRiskAndShowsTheWholeCommandWithHiddenCharactersMadeVisible() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let long = "rm -rf build \\\n  --one-file-system && echo " + String(repeating: "x", count: 1500)
        _ = try await h.shellTool.call(arguments: .init(command: long))
        let rm = try #require(h.presenter.asked.first)
        #expect(rm.risk == .destructive && rm.headline.contains("Risk: Can delete or overwrite files for good."))
        #expect(rm.detail == long.nonEmpty && rm.summary.count > 1500)
        _ = try await h.shellTool.call(arguments: .init(command: "echo safe\u{202E}evil\u{200B}"))
        #expect(h.presenter.asked[1].detail == "echo safe\\u{202E}evil\\u{200B}")
        #expect(h.process.specs[1].arguments == ["-lc", "echo safe\u{202E}evil\u{200B}"])
    }

    @Test func clampsTimeoutAndValidatesFolder() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        _ = try await h.shellTool.call(arguments: .init(command: "true", timeout: 9999))
        #expect(h.process.specs[0].timeout == .seconds(300))
        #expect(try await h.shellTool.call(arguments: .init(command: "true", directory: "~/nope")).contains("Working folder not found"))
        #expect(try await h.shellTool.call(arguments: .init(command: "  ")).contains("command"))
        #expect(h.presenter.asked.count == 1)
    }

    @Test func commandsTooLongToReviewAreRefusedBeforeAsking() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(try await h.shellTool.call(arguments: .init(command: "echo hi" + String(repeating: "\n", count: 40) + "rm -rf ~")).contains("too long"))
        #expect(try await h.shellTool.call(arguments: .init(command: String(repeating: "a", count: 2001))).contains("too long"))
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func truncatesLongOutputWithAHint() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: String(repeating: "x", count: 20_000), droppedBytes: 5_000) }
        let result = try await h.shellTool.call(arguments: .init(command: "yes"))
        #expect(result.count < Page.characters + 200 && result.contains("[output truncated: 19000 more bytes. Narrow it with grep, head or tail]"))
        h.process.reply { _ in ProcessResult(status: 2, output: "boom") }
        #expect(try await h.shellTool.call(arguments: .init(command: "false")) == "exit 2\nboom")
    }

    @Test func reportsATimeoutPlainly() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(status: 137, output: "partial", timedOut: true) }
        #expect(try await h.shellTool.call(arguments: .init(command: "sleep 99", timeout: 5)) == "Timed out after 5s and was killed.\npartial")
    }
}

struct LiveProcessTests {
    let runner = LiveProcessRunner()
    let zsh = "/bin/zsh"

    func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
    func waitUntilDead(_ pid: pid_t) async -> Bool {
        for _ in 0..<60 { if !alive(pid) { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return false
    }
    func pidFile() -> URL { FileManager.default.temporaryDirectory.appending(path: "rick-pid-\(UUID().uuidString)") }
    func readPID(_ file: URL) async -> pid_t? {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @Test func capturesOutputStatusAndStderr() async throws {
        let ok = try await runner.run(ProcessSpec(zsh, ["-c", "echo out; echo err >&2"]))
        #expect(ok.status == 0 && ok.output == "out\nerr\n" && !ok.timedOut)
        let failed = try await runner.run(ProcessSpec(zsh, ["-c", "exit 3"]))
        #expect(failed.status == 3)
        let folder = try await runner.run(ProcessSpec(zsh, ["-c", "pwd -P"], directory: URL(fileURLWithPath: "/private/tmp")))
        #expect(folder.output == "/private/tmp\n")
    }

    @Test func capsBufferedOutputAndCountsWhatWasDropped() async throws {
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "head -c 100000 /dev/zero | tr '\\0' x"], maxBytes: 1000))
        #expect(result.output.count == 1000 && result.droppedBytes == 99_000)
    }

    @Test func missingExecutableThrowsInsteadOfHanging() async {
        await #expect(throws: (any Error).self) { try await runner.run(ProcessSpec("/nonexistent/tool")) }
    }

    @Test func timeoutKillsTheWholeProcessGroup() async throws {
        let file = pidFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let started = ContinuousClock.now
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "sleep 60 & echo $! > \(file.path); wait"], timeout: .seconds(1)))
        #expect(result.timedOut && ContinuousClock.now - started < .seconds(10))
        let child = try #require(await readPID(file))
        #expect(await waitUntilDead(child), "the sleep child must die with its shell")
    }

    @Test func cancelKillsTheProcessGroup() async throws {
        let file = pidFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task { [runner, zsh] in try await runner.run(ProcessSpec(zsh, ["-c", "sleep 60 & echo $! > \(file.path); wait"], timeout: .seconds(120))) }
        let child = try #require(await readPID(file))
        #expect(alive(child))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await waitUntilDead(child), "cancelling must kill the sleep child, not just the shell")
    }

    @Test func loginShellRunsUserCommands() async throws {
        let result = try await runner.run(ProcessSpec("/bin/zsh", ["-lc", "echo $((6*7))"], timeout: .seconds(20)))
        #expect(result.output.hasSuffix("42\n") && result.status == 0)
    }

    @Test func aDaemonHoldingThePipeDoesNotHoldTheCall() async throws {
        let started = ContinuousClock.now
        let result = try await runner.run(ProcessSpec(zsh, ["-c", "echo hi; sleep 4 &"], timeout: .seconds(30)))
        #expect(result.output == "hi\n" && result.status == 0 && !result.timedOut)
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}
